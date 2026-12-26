import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Watches only a launch requested by this Host. Each menu gets one key.
@MainActor
final class AgentPromptMonitor {
    struct FolderTrust: Sendable {
        let original: AgentWorkflowInstance?
        let mode: AgentFolderTrustLaunchMode
        let lease: AgentPromptFolderTrustLease?
        let authorize: AgentPromptAction.AuthorizeFolder
        let checkWrite: @MainActor @Sendable (AgentProcessBinding) throws -> Void

        init(
            original: AgentWorkflowInstance? = nil,
            mode: AgentFolderTrustLaunchMode? = nil,
            lease: AgentPromptFolderTrustLease? = nil,
            authorize: @escaping AgentPromptAction.AuthorizeFolder,
            checkWrite: @escaping @MainActor @Sendable (AgentProcessBinding) throws -> Void = { _ in }
        ) {
            self.original = original
            self.mode = mode ?? original.map { .resume(conversationID: $0.conversationID) } ?? .fresh
            self.lease = lease
            self.authorize = authorize
            self.checkWrite = checkWrite
        }
    }

    private let hostID: UUID
    private let gate: AgentWorkflowInputGate
    private let provider: (String) -> (any AgentPromptProviding)?
    private let capture: (String) async throws -> AgentPromptAction.Snapshot?
    private let validate: (AgentWorkflowInstance) async throws -> Void
    private let authorizeHookReview: AgentPromptAction.AuthorizeHookReview?
    private let send: (AgentPromptAction, AgentPromptAction.Snapshot, AgentWorkflowInputGate.Claim, AgentWorkflowWriteAuthorization?, @escaping AgentPromptAction.CheckWrite) async throws -> Void
    private let onFailure: (Error) -> Void
    private let timeout: Duration
    private let pollInterval: Duration
    private let readyComposerSettleDelay: Duration
    private var tasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]

    init(
        hostID: UUID, gate: AgentWorkflowInputGate,
        timeout: Duration = .seconds(60), pollInterval: Duration = .milliseconds(200),
        readyComposerSettleDelay: Duration = AgentResumePromptGuard.defaultReadyComposerSettleDelay,
        provider: @escaping (String) -> (any AgentPromptProviding)?,
        capture: @escaping (String) async throws -> AgentPromptAction.Snapshot?,
        validate: @escaping (AgentWorkflowInstance) async throws -> Void,
        authorizeHookReview: AgentPromptAction.AuthorizeHookReview? = nil,
        send: @escaping (AgentPromptAction, AgentPromptAction.Snapshot, AgentWorkflowInputGate.Claim, AgentWorkflowWriteAuthorization?, @escaping AgentPromptAction.CheckWrite) async throws -> Void,
        onFailure: @escaping (Error) -> Void
    ) {
        self.hostID = hostID
        self.gate = gate
        self.provider = provider
        self.capture = capture
        self.validate = validate
        self.authorizeHookReview = authorizeHookReview
        self.send = send
        self.onFailure = onFailure
        self.timeout = timeout
        self.pollInterval = pollInterval
        self.readyComposerSettleDelay = readyComposerSettleDelay
    }

    convenience init(
        hostID: UUID, gate: AgentWorkflowInputGate,
        timeout: Duration = .seconds(60), pollInterval: Duration = .milliseconds(200),
        readyComposerSettleDelay: Duration = AgentResumePromptGuard.defaultReadyComposerSettleDelay,
        provider: @escaping (String) -> (any AgentPromptProviding)?,
        capture: @escaping (String) async throws -> AgentPromptAction.Snapshot?,
        validate: @escaping (AgentWorkflowInstance) async throws -> Void,
        authorizeHookReview: AgentPromptAction.AuthorizeHookReview? = nil,
        send: @escaping (AgentPromptAction, AgentPromptAction.Snapshot, AgentWorkflowInputGate.Claim, @escaping AgentPromptAction.CheckWrite) async throws -> Void,
        onFailure: @escaping (Error) -> Void
    ) {
        self.init(
            hostID: hostID,
            gate: gate,
            timeout: timeout,
            pollInterval: pollInterval,
            readyComposerSettleDelay: readyComposerSettleDelay,
            provider: provider,
            capture: capture,
            validate: validate,
            authorizeHookReview: authorizeHookReview,
            send: { action, snapshot, claim, authorization, checkWrite in
                try await send(action, snapshot, claim) {
                    try checkWrite()
                    if let authorization, !authorization.isUnused {
                        throw AgentPromptTrustRevokedError()
                    }
                }
            },
            onFailure: onFailure
        )
    }

    func start(workspace: WorkspacePaneIdentity, directory: String, claim: AgentWorkflowInputGate.Claim, previousRuntime: String? = nil, pluginID: String? = nil, folderTrust: FolderTrust? = nil) {
        tasks[claim.paneID]?.task.cancel()
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if tasks[claim.paneID]?.id == id {
                    tasks.removeValue(forKey: claim.paneID)
                }
            }
            do {
                try await run(workspace: workspace, directory: directory, claim: claim, previousRuntime: previousRuntime, pluginID: pluginID, folderTrust: folderTrust)
            } catch is CancellationError {
                // A ready composer, expiry or cancellation ends this watch.
            } catch {
                onFailure(error)
            }
        }
        tasks[claim.paneID] = (id, task)
    }

    func wait(paneID: String) async {
        await tasks[paneID]?.task.value
    }

    func shutdown() async {
        let pending = tasks.values.map(\.task)
        tasks.removeAll()
        for task in pending {
            task.cancel()
        }
        for task in pending {
            await task.value
        }
    }

    private func run(workspace: WorkspacePaneIdentity, directory: String, claim: AgentWorkflowInputGate.Claim, previousRuntime: String?, pluginID: String?, folderTrust: FolderTrust?) async throws {
        if let original = folderTrust?.original {
            guard
                original.hostID == hostID, original.paneID == claim.paneID,
                original.workspacePane.isSamePane(as: workspace), AgentFolderTrustPath.matches(original.workingDirectory, directory),
                original.processRuntimeID == previousRuntime, original.pluginID == pluginID else { return }
        } else if folderTrust != nil {
            guard pluginID != nil else { return }
        }
        let monitorDeadline = ContinuousClock.now.advanced(by: timeout)
        let trustDeadline = folderTrust?.lease?.deadline.map { min(monitorDeadline, $0) } ?? monitorDeadline
        let checkWrite: AgentPromptAction.CheckWrite = {
            try Task.checkCancellation()
            guard ContinuousClock.now < monitorDeadline else { throw CancellationError() }
        }
        let checkTrustWrite: @MainActor @Sendable (AgentProcessBinding) throws -> Void = { binding in
            try checkWrite()
            guard ContinuousClock.now < trustDeadline, folderTrust?.lease?.isValid != false else {
                throw AgentPromptTrustRevokedError()
            }
            try folderTrust?.checkWrite(binding)
        }
        let captureStartup: @MainActor @Sendable () async throws -> AgentPromptAction.Snapshot? = { [self] in
            try checkWrite()
            let snapshot = try await self.capture(claim.paneID)
            try checkWrite()
            if
                let snapshot,
                let provider = self.provider(snapshot.binding.pluginID),
                let inspection = AgentPromptAction.composerInspection(snapshot.terminal, provider: provider),
                AgentStartupComposerSettleTracker.stopsPromptMonitorImmediately(inspection) {
                throw CancellationError()
            }
            return snapshot
        }
        @MainActor
        final class PendingPrompts {
            var remaining: Set<AgentPromptAction>
            init(_ remaining: Set<AgentPromptAction>) {
                self.remaining = remaining
            }
        }
        var expected: AgentWorkflowInstance?
        var settleTracker = AgentStartupComposerSettleTracker(delay: readyComposerSettleDelay)
        var initialPending: Set<AgentPromptAction> = [.skipUpdate, .skipFeedback, .skipHookReview]
        if folderTrust != nil {
            initialPending.insert(.trustFolder)
        }
        let pending = PendingPrompts(initialPending)
        func pruneExpiredTrust() {
            guard pending.remaining.contains(.trustFolder) else { return }
            if ContinuousClock.now >= trustDeadline || folderTrust?.lease?.isValid == false {
                pending.remaining.remove(.trustFolder)
            }
        }
        let authorizeFolder: AgentPromptAction.AuthorizeFolder? = folderTrust.map { trust in
            { @Sendable binding in
                guard ContinuousClock.now < trustDeadline else { return false }
                if let lease = trust.lease {
                    do {
                        try await lease.validate()
                    } catch is AgentPromptTrustRevokedError {
                        return false
                    }
                }
                return try await trust.authorize(binding)
            }
        }
        while ContinuousClock.now < monitorDeadline {
            try Task.checkCancellation()
            try gate.validate(claim)
            pruneExpiredTrust()
            if pending.remaining.isEmpty {
                return
            }
            do {
                if let snapshot = try await captureStartup() {
                    guard
                        snapshot.binding.paneID == claim.paneID, snapshot.binding.workspacePane.isSamePane(as: workspace),
                        pluginID == nil || snapshot.binding.pluginID == pluginID,
                        AgentFolderTrustPath.matches(snapshot.directory, directory),
                        snapshot.binding.runtimeID != previousRuntime,
                        let processID = Int32(snapshot.binding.processID),
                        let provider = provider(snapshot.binding.pluginID) else { return }
                    if expected == nil {
                        let expectedConversationID: String = if let originalID = folderTrust?.original?.conversationID {
                            originalID
                        } else if case let .resume(conversationID) = folderTrust?.mode {
                            conversationID
                        } else {
                            ""
                        }
                        expected = .init(
                            hostID: hostID, pluginID: snapshot.binding.pluginID, processID: processID,
                            processRuntimeID: snapshot.binding.runtimeID, workspacePane: workspace, paneID: claim.paneID,
                            conversationID: expectedConversationID, displayName: "", workingDirectory: directory, capabilities: nil, readiness: .unavailable
                        )
                    }
                    guard let expected, snapshot.binding.matches(expected) else { return }
                    try await validate(expected)
                    pruneExpiredTrust()
                    if pending.remaining.isEmpty {
                        return
                    }
                    let inspection = AgentPromptAction.composerInspection(snapshot.terminal, provider: provider)
                    switch settleTracker.observeForPromptGuard(inspection) {
                    case .endStartup:
                        return
                    case .waitSettlingSplash:
                        try await Task.sleep(for: pollInterval)
                        continue
                    case .checkPrompts:
                        break
                    }
                    do {
                        if
                            let handled = try await AgentPromptAction.handleIfPresent(
                                original: expected, provider: provider, pending: pending.remaining, resuming: false,
                                folderTrustMode: folderTrust?.mode,
                                initial: snapshot,
                                authorizeFolder: authorizeFolder,
                                verifyFolder: authorizeFolder,
                                authorizeHookReview: authorizeHookReview,
                                authorize: { action in
                                    guard action == .trustFolder else { return nil }
                                    return folderTrust?.lease?.writeAuthorization
                                },
                                onRevoke: { revoked in
                                    pending.remaining.remove(revoked)
                                },
                                gate: gate, claim: claim, validate: {
                                    try checkWrite()
                                    try await self.validate(expected)
                                    try checkWrite()
                                },
                                capture: { try await captureStartup() },
                                send: { action, current, claim, authorization in
                                    try checkWrite()
                                    if action == .trustFolder {
                                        try checkTrustWrite(current.binding)
                                    }
                                    do {
                                        try await self.send(action, current, claim, authorization) {
                                            try checkWrite()
                                            if action == .trustFolder {
                                                try checkTrustWrite(current.binding)
                                            }
                                        }
                                    } catch is AgentWorkflowError
                                        where action == .trustFolder && authorization != nil
                                        && (try? self.gate.validate(claim)) != nil
                                        && folderTrust?.lease?.isValid == false {
                                        throw AgentPromptTrustRevokedError()
                                    }
                                }
                            ) {
                            settleTracker.reset()
                            pending.remaining.remove(handled)
                        }
                    } catch is AgentPromptTrustRevokedError {
                        pending.remaining.remove(.trustFolder)
                    }
                    if pending.remaining.isEmpty {
                        return
                    }
                } else if expected != nil {
                    return
                }
            } catch is AgentWorkflowInspectionUnavailable {
                // Discovery can lag behind the newly launched native process.
            }
            try await Task.sleep(for: pollInterval)
        }
    }
}
