import CtrlxServerCore
import AntigravityPluginCore
import CodexPluginCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

/// One restart per native conversation until a later verified reply succeeds.
/// Persist before exit: an interrupted launch is never replayed after Host restart.
package actor AgentMessageAutoResume {
    package static let startupTimeout = "The resumed Agent did not become ready. Check its terminal; nothing was retried."
    package static let launchTokenEnvKey = AgentLaunchTokens.autoResumeEnvKey

    /// Only a verified rejection before exit may release the conversation's budget.
    package struct PreflightFailure: LocalizedError {
        package let reason: String

        package init(reason: String) {
            self.reason = reason
        }

        package var errorDescription: String? {
            reason
        }
    }

    @MainActor
    package static func validateBeforeRestart(
        _ original: AgentWorkflowInstance, timeout: Duration = .seconds(5),
        validate: @MainActor @Sendable () async throws -> Void,
        inspect: @MainActor @Sendable () async throws -> AgentWorkflowInstance
    ) async throws {
        do {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while true {
                try Task.checkCancellation()
                try await validate()
                var issue = "The Agent's current process or input could not be verified. Check its terminal before trying again."
                do {
                    let live = try await inspect()
                    guard live.matchesBinding(original), live.capabilityIssue == nil else {
                        throw AgentRestartError(live.capabilityIssue ?? "The Agent process or conversation changed. Nothing was restarted.")
                    }
                    switch live.readiness {
                    case .ready:
                        try await validate()
                        return
                    case .draft:
                        throw AgentRestartError("The Agent has unsent terminal input. Its draft was kept.")
                    case .awaitingHuman:
                        throw AgentRestartError("The Agent needs an answer or approval. Continue in its terminal.")
                    case .busy:
                        issue = "The Agent is still working. Its current work was kept."
                    case .unavailable:
                        issue = live.inputIssue ?? issue
                    }
                } catch is AgentWorkflowInspectionUnavailable {
                    // A native failure can precede the terminal's idle prompt.
                } catch is AgentWorkflowCatalogChanged {
                    // Another pane's transient catalog change retries within the deadline.
                }
                guard ContinuousClock.now < deadline else { throw AgentRestartError(issue) }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            throw PreflightFailure(reason: error.localizedDescription)
        }
    }

    package struct StartupInspection: Sendable {
        package let instance: AgentWorkflowInstance
        package let isStartupSplashSkeleton: Bool

        package init(instance: AgentWorkflowInstance, isStartupSplashSkeleton: Bool = false) {
            self.instance = instance
            self.isStartupSplashSkeleton = isStartupSplashSkeleton
        }
    }

    package static func waitForReady(
        _ original: AgentWorkflowInstance, timeout: Duration = .seconds(60),
        deadline explicitDeadline: ContinuousClock.Instant? = nil,
        readyComposerSettleDelay: Duration = AgentStartupComposerSettleTracker.defaultDelay,
        validate: @Sendable () async throws -> Void,
        startupPrompts: Set<AgentPromptAction> = [.skipUpdate],
        handleStartup: @Sendable (Set<AgentPromptAction>) async throws -> AgentPromptAction? = { _ in nil },
        snapshot: @Sendable () async throws -> [AgentWorkflowInstance],
        inspect: @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    ) async throws -> AgentWorkflowInstance {
        try await waitForReady(
            original,
            timeout: timeout,
            deadline: explicitDeadline,
            readyComposerSettleDelay: readyComposerSettleDelay,
            validate: validate,
            startupPrompts: startupPrompts,
            handleStartup: handleStartup,
            snapshot: snapshot,
            inspectStartup: { candidate in
                try await StartupInspection(instance: inspect(candidate))
            }
        )
    }

    package static func waitForReady(
        _ original: AgentWorkflowInstance, timeout: Duration = .seconds(60),
        deadline explicitDeadline: ContinuousClock.Instant? = nil,
        readyComposerSettleDelay: Duration = AgentStartupComposerSettleTracker.defaultDelay,
        validate: @Sendable () async throws -> Void,
        startupPrompts: Set<AgentPromptAction> = [.skipUpdate],
        handleStartup: @Sendable (Set<AgentPromptAction>) async throws -> AgentPromptAction? = { _ in nil },
        snapshot: @Sendable () async throws -> [AgentWorkflowInstance],
        inspectStartup: @Sendable (AgentWorkflowInstance) async throws -> StartupInspection
    ) async throws -> AgentWorkflowInstance {
        let deadline = explicitDeadline ?? ContinuousClock.now.advanced(by: timeout)
        var pending = startupPrompts
        var startupReadiness = AgentStartupComposerSettleTracker(delay: readyComposerSettleDelay)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw AgentRestartError(startupTimeout)
            }
            try await validate()
            do {
                if !pending.isEmpty {
                    guard ContinuousClock.now < deadline else {
                        throw AgentRestartError(startupTimeout)
                    }
                    if let handled = try await handleStartup(pending) {
                        startupReadiness.reset()
                        pending.remove(handled)
                    }
                }
                if let current = try await snapshot().first(where: { $0.agentID == original.agentID }), !current.conversationID.isEmpty {
                    guard current.matchesConversation(original), current.workingDirectory == original.workingDirectory else {
                        throw AgentRestartError("The resumed Agent conversation changed. Nothing was retried.")
                    }
                    if current.processRuntimeID != original.processRuntimeID {
                        if
                            current.capabilityIssue == nil,
                            startupReadiness.recordObservedProcess(
                                processID: current.processID,
                                processRuntimeID: current.processRuntimeID
                            ) == .processChanged {
                            try await validate()
                            throw AgentRestartError("The resumed Agent changed. Nothing was retried.")
                        }
                        let sample = try await inspectStartup(current)
                        let live = sample.instance
                        guard live.matchesBinding(current) else {
                            throw AgentRestartError("The resumed Agent changed. Nothing was retried.")
                        }
                        let observedReadiness: AgentWorkflowReadiness = (live.capabilityIssue == nil && live.readiness == .ready) ? .ready : .unavailable
                        let state = startupReadiness.observeForReadinessWait(
                            processID: live.processID,
                            processRuntimeID: live.processRuntimeID,
                            readiness: observedReadiness,
                            isStartupSplashSkeleton: sample.isStartupSplashSkeleton,
                            canPinProcess: live.capabilityIssue == nil
                        )
                        switch state {
                        case .processChanged:
                            try await validate()
                            throw AgentRestartError("The resumed Agent changed. Nothing was retried.")
                        case .settled:
                            try await validate()
                            return live
                        case .settlingSplash:
                            break
                        case .notReady:
                            guard live.capabilityIssue != nil || [.busy, .unavailable].contains(live.readiness) else {
                                throw AgentRestartError("The resumed Agent needs input or has a terminal draft. Nothing was retried.")
                            }
                        }
                    } else {
                        startupReadiness.reset()
                    }
                } else {
                    startupReadiness.reset()
                }
            } catch let changed as AgentWorkflowCatalogChanged {
                if
                    let observed = changed.observedByPane[original.paneID],
                    observed.processRuntimeID != original.processRuntimeID,
                    startupReadiness.recordObservedProcess(
                        processID: observed.processID,
                        processRuntimeID: observed.processRuntimeID
                    ) == .processChanged {
                    try await validate()
                    throw AgentRestartError("The resumed Agent changed. Nothing was retried.")
                }
                startupReadiness.reset()
            } catch is AgentWorkflowInspectionUnavailable {
                startupReadiness.reset()
                // The native process and composer may not be verifiable during startup.
            }
            guard ContinuousClock.now < deadline else {
                throw AgentRestartError(startupTimeout)
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    package static func belongsToLatestRoleMessage(_ message: AgentMessage, orbie: OrbieRecord, orbiters: OrbiterIndex, afterResume: Bool = false) -> Bool {
        guard orbie.enabled else { return false }
        let matches: (AgentWorkflowInstance?) -> Bool = { binding in
            guard let binding else { return false }
            if
                afterResume,
                binding.hostID == message.instance.hostID, binding.pluginID == message.instance.pluginID,
                binding.workspacePane.isSamePane(as: message.instance.workspacePane),
                binding.workingDirectory == message.instance.workingDirectory {
                // Role refresh can see the new process before its native conversation.
                // This permits waiting; waitForReady still verifies the original conversation.
                return binding.conversationID.isEmpty || binding.matchesConversation(message.instance)
            }
            return binding.matchesBinding(message.instance)
                || (binding.conversationID.isEmpty && binding.matchesProcess(message.instance))
        }
        if orbie.messageIDs.last == message.id, matches(orbie.binding) {
            return true
        }
        return orbiters.agents.contains {
            $0.messageIDs.last == message.id && $0.bot?.revision == message.botRevision && matches($0.binding)
        }
    }

    private struct Attempt: Codable, Equatable, Sendable {
        package let agentID: AgentID
        package let pluginID: String
        package let conversationID: String
        package let messageID: UUID
        package var notStarted: Bool?
        package var folderTrustClaimed: Bool?
        package var originalProcessRuntimeID: String?
        package var workingDirectory: String?
        package var folderIdentities: [String: RoomDirectoryClient.FolderIdentity]?
        package var launchToken: String?
    }

    private let file: URL
    private let store: AgentMessageStore
    private let orbiePaths: CtrlxPaths?
    private let eligible: @Sendable (AgentMessage) async throws -> Bool
    private let verifyLegacyProcess: @Sendable (AgentWorkflowInstance) async throws -> Bool
    private let restart: @Sendable (AgentMessage, UUID, @escaping @Sendable () async throws -> Void) async throws -> Void
    private let onFailure: @Sendable (String) -> Void
    private var busy = Set<AgentID>()
    private var startupFolderTrust: StartupFolderTrust?

    package init(
        file: URL, store: AgentMessageStore,
        orbiePaths: CtrlxPaths? = nil,
        eligible: @escaping @Sendable (AgentMessage) async throws -> Bool,
        verifyLegacyProcess: @escaping @Sendable (AgentWorkflowInstance) async throws -> Bool = { _ in false },
        restart: @escaping @Sendable (AgentMessage, UUID, @escaping @Sendable () async throws -> Void) async throws -> Void,
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.file = file
        self.store = store
        self.orbiePaths = orbiePaths
        self.eligible = eligible
        self.verifyLegacyProcess = verifyLegacyProcess
        self.restart = restart
        self.onFailure = onFailure
    }

    package func completed(_ message: AgentMessage) async {
        guard
            [.failed, .succeeded].contains(message.status), message.completedAt != nil,
            message.nativeEvent != nil, message.nativeEvent?.kind != .interrupted, !message.instance.conversationID.isEmpty else { return }
        do {
            guard try await eligible(message) else { return }
            var attempts = try load()
            let sameConversation: (Attempt) -> Bool = {
                $0.agentID == message.agentID && $0.pluginID == message.instance.pluginID
                    && $0.conversationID == message.instance.conversationID
            }
            let failure = AgentAuthenticationFailure.matches(pluginID: message.instance.pluginID, text: message.answer ?? message.issue ?? "")
            guard failure else {
                if message.status == .succeeded, attempts.contains(where: sameConversation) {
                    attempts.removeAll(where: sameConversation)
                    try save(attempts)
                }
                return
            }
            guard try await store.message(message.id)?.recovery == nil else { return }
            // Another Agent can update the shared ledger during the actor hop.
            attempts = try load()
            guard busy.insert(message.agentID).inserted else {
                try await explainSkip(message, reason: "Another automatic recovery is still in progress. Check the Agent terminal before trying again.")
                return
            }
            defer { busy.remove(message.agentID) }
            var releasedPrior: Attempt?
            if let prior = attempts.first(where: { $0.messageID == message.id || (sameConversation($0) && $0.notStarted != true) }) {
                var released = false
                var reason = "A previous recovery attempt already used this conversation's automatic recovery. Open the Agent terminal to use Exit and Resume or sign in again."
                if prior.messageID != message.id, prior.notStarted == nil {
                    reason = "A previous recovery attempt cannot be confirmed as never started. Open the Agent terminal to use Exit and Resume or sign in again."
                    do { released = try await legacyAttemptDidNotStart(prior, for: message) }
                    catch { reason = "The previous recovery could not be checked: \(error.localizedDescription) Open the Agent terminal before trying again." }
                    guard try await eligible(message) else { return }
                    attempts = try load()
                    guard attempts.contains(prior) else {
                        try await explainSkip(message, reason: "The previous recovery record changed while it was being checked. Open the Agent terminal before trying again.")
                        return
                    }
                }
                guard released else {
                    try await explainSkip(message, reason: reason)
                    return
                }
                releasedPrior = prior
            }
            var folderIdentities: [String: RoomDirectoryClient.FolderIdentity]?
            if let paths = orbiePaths, AgentFolderTrustPath.matches(message.instance.workingDirectory, paths.orbieDirectory.path) {
                @Dependency(RoomDirectoryClient.self) var directories
                let required = [paths.ctrlxRoot.path, paths.orbieDirectory.deletingLastPathComponent().path, paths.orbieDirectory.path]
                var pinned: [String: RoomDirectoryClient.FolderIdentity] = [:]
                for path in required {
                    if let identity = await directories.folderTrustIdentity(path) {
                        pinned[path] = identity
                    }
                }
                if pinned.count == required.count {
                    folderIdentities = pinned
                }
                // Another Agent may update the shared ledger during the async directory checks.
                guard try await eligible(message), try await store.message(message.id)?.recovery == nil else { return }
            }
            // Reload right before mutating so concurrent Agents' ledger entries are never overwritten.
            attempts = try load()
            if let conflicting = attempts.first(where: { $0.messageID == message.id || (sameConversation($0) && $0.notStarted != true) }), conflicting != releasedPrior {
                try await explainSkip(message, reason: "The recovery record changed while preparing automatic recovery. Open the Agent terminal before trying again.")
                return
            }
            let retryID = UUID()
            attempts.removeAll { $0.agentID == message.agentID }
            attempts.append(.init(
                agentID: message.agentID,
                pluginID: message.instance.pluginID,
                conversationID: message.instance.conversationID,
                messageID: message.id,
                notStarted: false,
                originalProcessRuntimeID: message.instance.processRuntimeID,
                workingDirectory: message.instance.workingDirectory,
                folderIdentities: folderIdentities,
                launchToken: retryID.uuidString
            ))
            try save(attempts)
            do {
                try await update(.init(retryMessageID: retryID, phase: .restarting), for: message)
                try Task.checkCancellation()
                try await restart(message, retryID) { [self] in
                    try await update(.init(retryMessageID: retryID, phase: .resending, detail: "Agent resumed. Resending your last message."), for: message)
                }
                let retry = try await store.message(retryID)
                guard
                    let retry, retry.retryOf == message.id,
                    retry.nativeEvent != nil || [.awaitingAcceptance, .running, .succeeded].contains(retry.status) else {
                    throw AgentRestartError(retry?.issue ?? "The retry was not confirmed as submitted. Check the Agent terminal before sending again.")
                }
                try await update(.init(retryMessageID: retryID, phase: .completed), for: message)
            } catch {
                try await update(.init(retryMessageID: retryID, phase: .failed, detail: error.localizedDescription), for: message)
                if error is PreflightFailure {
                    // Reload after suspension: a newer successful reply may have cleared the budget.
                    var current = try load()
                    if let index = current.firstIndex(where: { $0.messageID == message.id && sameConversation($0) }) {
                        current[index].notStarted = true
                        try save(current)
                    }
                }
            }
        } catch { onFailure("Could not automatically resume Agent: \(error.localizedDescription)") }
    }

    private func legacyAttemptDidNotStart(_ attempt: Attempt, for message: AgentMessage) async throws -> Bool {
        guard
            message.retryOf == nil,
            let original = try await store.message(attempt.messageID), original.retryOf == nil,
            [.failed, .succeeded].contains(original.status), let completed = original.completedAt, completed <= message.createdAt,
            original.nativeEvent != nil, original.nativeEvent?.kind != .interrupted,
            original.agentID == attempt.agentID, original.instance.pluginID == attempt.pluginID,
            original.instance.conversationID == attempt.conversationID,
            original.instance.matchesBinding(message.instance), !original.instance.processRuntimeID.isEmpty,
            original.instance.workingDirectory == message.instance.workingDirectory,
            AgentAuthenticationFailure.matches(pluginID: original.instance.pluginID, text: original.answer ?? original.issue ?? ""),
            let recovery = original.recovery, recovery.phase == .failed,
            // This historical rejection was thrown only by the pre-exit validator.
            recovery.detail == "The Agent is not idle or has unsent input. Its current work and draft were kept.",
            try await store.message(recovery.retryMessageID) == nil else { return false }
        guard try await verifyLegacyProcess(original.instance) else { return false }
        guard try await store.message(original.id) == original else { return false }
        return try await store.message(recovery.retryMessageID) == nil
    }

    private func explainSkip(_ original: AgentMessage, reason: String) async throws {
        let recovery = RichChatMessage.Recovery(retryMessageID: UUID(), phase: .failed, detail: reason)
        try await store.update(original.id) { message in
            guard message.nativeEvent == original.nativeEvent, !message.isPending, message.recovery == nil else { return }
            message.recovery = recovery
        }
    }

    private func update(_ recovery: RichChatMessage.Recovery, for original: AgentMessage) async throws {
        try await store.update(original.id) { message in
            guard message.nativeEvent == original.nativeEvent, !message.isPending else { return }
            if let existing = message.recovery, existing.retryMessageID == recovery.retryMessageID, [.failed, .completed, .interrupted].contains(existing.phase) {
                return
            }
            message.recovery = recovery
        }
    }

    private func load() throws -> [Attempt] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([Attempt].self, from: Data(contentsOf: file))
    }

    private func save(_ attempts: [Attempt]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(attempts).write(to: file, options: .atomic)
    }
}

extension AgentMessageAutoResume {
    private func folderTrustIndex(for message: AgentMessage, in attempts: [Attempt]) -> Int? {
        let matches = attempts.indices.filter { attempts[$0].agentID == message.agentID || attempts[$0].messageID == message.id }
        guard matches.count == 1, let index = matches.first else { return nil }
        let attempt = attempts[index]
        guard
            attempt.notStarted == false, attempt.folderTrustClaimed != true,
            attempt.agentID == message.agentID, attempt.messageID == message.id,
            attempt.pluginID == message.instance.pluginID, attempt.conversationID == message.instance.conversationID else { return nil }
        return index
    }

    package struct StartupFolderTrust: Sendable {
        package let message: AgentMessage
        package let resumed: AgentWorkflowInstance
        package let pinnedFolders: [String: RoomDirectoryClient.FolderIdentity]
        package let launchToken: String

        package func validate(gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim, messages: AgentMessageService) async throws {
            // The new Host has no pre-restart human input claim. Any edit since
            // the input gate was installed gives the user exclusive control.
            guard claim.generation == 0, try await messages.availability(message.agentID) == nil else { throw CancellationError() }
            try gate.validate(claim)
        }
    }

    /// Persists permanent revocation (e.g. after a re-check mismatch) so a later
    /// Host restart cannot re-arm folder trust for this recovery attempt.
    package func revokeFolderTrust(for message: AgentMessage) async {
        do {
            var attempts = try load()
            guard let index = folderTrustIndex(for: message, in: attempts) else { return }
            attempts[index].folderTrustClaimed = true
            try save(attempts)
        } catch {
            onFailure("Could not persist folder-trust revocation: \(error.localizedDescription)")
        }
    }

    /// Pin the persisted process before role refresh can adopt a replacement, and
    /// before message startup collapses both restarting and resending into interrupted.
    /// Only managed Orbie records carrying complete pre-exit and process-bound launch proof qualify across Host restarts.
    package func prepareStartupFolderTrust(orbie: OrbieStore) async {
        do {
            let role = try await orbie.load()
            guard
                role.enabled, role.pendingMessageID == nil, let id = role.messageIDs.last,
                let resumed = role.binding,
                OrbieResumeFolderTrust.supportedPluginIDs.contains(resumed.pluginID),
                resumed.workingDirectory == orbie.paths.orbieDirectory.path,
                let message = try await store.message(id), let recovery = message.recovery,
                recovery.phase == .restarting || (recovery.phase == .failed && recovery.detail == Self.startupTimeout),
                message.retryOf == nil, message.chatDelivery == nil, [.succeeded, .failed].contains(message.status),
                let completed = message.completedAt, let event = message.nativeEvent, event.kind != .interrupted,
                AgentAuthenticationFailure.matches(pluginID: message.instance.pluginID, text: message.answer ?? message.issue ?? ""),
                resumed.pluginID == message.instance.pluginID, resumed.agentID == message.agentID,
                resumed.workspacePane.isSamePane(as: message.instance.workspacePane),
                resumed.paneID == message.instance.paneID, resumed.processRuntimeID != message.instance.processRuntimeID,
                resumed.conversationID.isEmpty || resumed.matchesConversation(message.instance),
                let started = AgentSessionIdentityClient.startDate(runtimeID: resumed.processRuntimeID, processID: resumed.processID),
                // A later manual resume of the same conversation must not inherit a timed-out attempt.
                started >= completed, started <= completed.addingTimeInterval(60),
                try await store.message(recovery.retryMessageID) == nil else { return }
            let attempts = try load()
            guard let index = folderTrustIndex(for: message, in: attempts) else { return }
            let attempt = attempts[index]
            let requiredPaths = [
                orbie.paths.ctrlxRoot.path,
                orbie.paths.orbieDirectory.deletingLastPathComponent().path,
                orbie.paths.orbieDirectory.path,
            ]
            // Old or incomplete recovery records lack pre-exit runtime/folder/process-launch proof and stay manual.
            guard
                attempt.originalProcessRuntimeID == message.instance.processRuntimeID,
                attempt.workingDirectory == orbie.paths.orbieDirectory.path,
                let launchToken = attempt.launchToken, !launchToken.isEmpty,
                UUID(uuidString: launchToken) != nil,
                launchToken == recovery.retryMessageID.uuidString,
                let savedFolders = attempt.folderIdentities,
                Set(savedFolders.keys) == Set(requiredPaths) else { return }
            @Dependency(WorkspaceAgentProcessClient.self) var processes
            guard
                let environment = await processes.environment(String(resumed.processID), resumed.processRuntimeID),
                environment[Self.launchTokenEnvKey] == launchToken else { return }
            @Dependency(RoomDirectoryClient.self) var directories
            for path in requiredPaths {
                guard let expected = savedFolders[path], await directories.folderTrustIdentity(path) == expected else {
                    return
                }
            }
            startupFolderTrust = StartupFolderTrust(
                message: message,
                resumed: resumed,
                pinnedFolders: savedFolders,
                launchToken: launchToken
            )
        } catch {
            onFailure("Could not check Orbie's previous folder prompt: \(error.localizedDescription)")
        }
    }

    package func takeStartupFolderTrust() -> StartupFolderTrust? {
        defer { startupFolderTrust = nil }
        return startupFolderTrust
    }

    /// Non-consuming re-verification used after the final screen capture to detect
    /// directory/ACL/role/process changes without spending the attempt ledger a second time.
    package func verifyFolderTrust(
        for message: AgentMessage, process: AgentProcessBinding, orbie: OrbieStore,
        pinnedFolders: [String: RoomDirectoryClient.FolderIdentity]? = nil,
        startup: StartupFolderTrust? = nil
    ) async throws -> Bool {
        let foldersToVerify = startup?.pinnedFolders ?? pinnedFolders
        if let foldersToVerify {
            guard !foldersToVerify.isEmpty else { return false }
            @Dependency(RoomDirectoryClient.self) var directories
            for (path, expected) in foldersToVerify {
                guard await directories.folderTrustIdentity(path) == expected else { return false }
            }
        }
        if let startup {
            guard startup.message.id == message.id, process.matches(startup.resumed) else { return false }
            @Dependency(WorkspaceAgentProcessClient.self) var processes
            guard
                let environment = await processes.environment(process.processID, process.runtimeID),
                environment[Self.launchTokenEnvKey] == startup.launchToken else { return false }
        }
        return try await orbie.authorizesFolderTrust(messageID: message.id, original: message.instance, process: process, atStartup: startup != nil)
    }

    /// Non-consuming re-verification for live Orbiter automatic Exit and Resume.
    package func verifyOrbiterFolderTrust(
        for message: AgentMessage,
        process: AgentProcessBinding,
        orbie: OrbieStore,
        orbiters: OrbiterStore,
        pinnedFolder: RoomDirectoryClient.FolderIdentity
    ) async throws -> Bool {
        guard OrbieResumeFolderTrust.supportedPluginIDs.contains(message.instance.pluginID) else { return false }
        @Dependency(RoomDirectoryClient.self) var directories
        guard await directories.folderTrustIdentity(message.instance.workingDirectory) == pinnedFolder else { return false }
        guard try await orbie.load().enabled else { return false }
        return try await orbiters.authorizesFolderTrust(
            messageID: message.id,
            botRevision: message.botRevision,
            original: message.instance,
            process: process
        )
    }

    /// Consume the one Enter before dispatch. Even a lost tmux acknowledgement
    /// or a Host crash must never authorize the same key a second time.
    package func claimFolderTrust(
        for message: AgentMessage, process: AgentProcessBinding, orbie: OrbieStore,
        pinnedFolders: [String: RoomDirectoryClient.FolderIdentity]? = nil,
        startup: StartupFolderTrust? = nil
    ) async throws -> Bool {
        let foldersToVerify = startup?.pinnedFolders ?? pinnedFolders
        if let foldersToVerify {
            guard !foldersToVerify.isEmpty else { return false }
            @Dependency(RoomDirectoryClient.self) var directories
            for (path, expected) in foldersToVerify {
                guard await directories.folderTrustIdentity(path) == expected else { return false }
            }
        }
        if let startup {
            guard startup.message.id == message.id, process.matches(startup.resumed) else { return false }
            @Dependency(WorkspaceAgentProcessClient.self) var processes
            guard
                let environment = await processes.environment(process.processID, process.runtimeID),
                environment[Self.launchTokenEnvKey] == startup.launchToken else { return false }
            switch message.instance.pluginID {
            case "codex":
                @Dependency(CodexNativeChatClient.self) var native
                guard
                    let tui = await native.binding(startup.resumed.processID, startup.resumed.processRuntimeID),
                    tui.runtimeID == process.runtimeID, tui.resumingWithHookBypass == true, tui.conversationID == nil else { return false }
            case "antigravity":
                @Dependency(AgentSessionIdentityClient.self) var identities
                guard
                    startup.resumed.conversationID.isEmpty,
                    let completed = message.completedAt,
                    let started = AgentSessionIdentityClient.startDate(runtimeID: startup.resumed.processRuntimeID, processID: startup.resumed.processID),
                    started >= completed, started <= completed.addingTimeInterval(60),
                    identities.runtimeID(process.processID) == startup.resumed.processRuntimeID else { return false }
                let invocation = try await processes.invocation(process.processID, process.runtimeID)
                guard
                    AntigravityPluginCore.validatesFolderTrustLaunch(
                        invocation,
                        mode: .resume(conversationID: message.instance.conversationID),
                        directory: message.instance.workingDirectory
                    ) else { return false }
            default:
                return false
            }
        }
        guard
            let saved = try await store.message(message.id), !saved.isPending,
            saved.instance.matchesBinding(message.instance), saved.nativeEvent == message.nativeEvent,
            saved.instance.workingDirectory == message.instance.workingDirectory, saved.instance.paneID == message.instance.paneID,
            let recovery = saved.recovery, try await store.message(recovery.retryMessageID) == nil else { return false }
        if let startup {
            guard
                let previous = startup.message.recovery,
                recovery.retryMessageID == previous.retryMessageID,
                previous.phase == .restarting ? recovery.phase == .interrupted : recovery == previous,
                saved.completedAt == message.completedAt, saved.retryOf == nil, saved.chatDelivery == nil,
                saved.status == message.status, saved.answer == message.answer, saved.issue == message.issue else { return false }
        } else {
            guard recovery.phase == .restarting else { return false }
        }
        guard try await orbie.authorizesFolderTrust(messageID: message.id, original: message.instance, process: process, atStartup: startup != nil) else { return false }
        var attempts = try load()
        guard let index = folderTrustIndex(for: message, in: attempts) else { return false }
        if let startup, attempts[index].launchToken != startup.launchToken {
            return false
        }
        attempts[index].folderTrustClaimed = true
        try save(attempts)
        return true
    }

    /// Dedicated one-shot folder-trust claim for live Orbiter automatic Exit and Resume.
    /// Verifies Orbie enabled state, unique Orbiter record/binding/bot/latest-message ownership,
    /// pinned directory identity, and consumes the attempt's single Enter budget before dispatch.
    package func claimOrbiterFolderTrust(
        for message: AgentMessage,
        process: AgentProcessBinding,
        orbie: OrbieStore,
        orbiters: OrbiterStore,
        pinnedFolder: RoomDirectoryClient.FolderIdentity
    ) async throws -> Bool {
        guard OrbieResumeFolderTrust.supportedPluginIDs.contains(message.instance.pluginID) else { return false }
        @Dependency(RoomDirectoryClient.self) var directories
        guard await directories.folderTrustIdentity(message.instance.workingDirectory) == pinnedFolder else { return false }
        guard
            let saved = try await store.message(message.id), !saved.isPending,
            saved.instance.matchesBinding(message.instance), saved.nativeEvent == message.nativeEvent,
            saved.instance.workingDirectory == message.instance.workingDirectory, saved.instance.paneID == message.instance.paneID,
            saved.botRevision == message.botRevision,
            let recovery = saved.recovery, recovery.phase == .restarting,
            try await store.message(recovery.retryMessageID) == nil else { return false }
        guard try await orbie.load().enabled else { return false }
        guard
            try await orbiters.authorizesFolderTrust(
                messageID: message.id,
                botRevision: message.botRevision,
                original: message.instance,
                process: process
            ) else { return false }
        var attempts = try load()
        guard let index = folderTrustIndex(for: message, in: attempts) else { return false }
        attempts[index].folderTrustClaimed = true
        try save(attempts)
        return true
    }
}
