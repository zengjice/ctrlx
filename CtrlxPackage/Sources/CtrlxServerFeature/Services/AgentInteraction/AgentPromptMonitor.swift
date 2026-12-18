import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Watches only a launch requested by this Host. Each menu gets one key.
@MainActor
final class AgentPromptMonitor {
    struct FolderTrust: Sendable {
        let original: AgentWorkflowInstance
        let authorize: AgentPromptAction.AuthorizeFolder
        let checkWrite: @MainActor @Sendable (AgentProcessBinding) throws -> Void
    }

    private let hostID: UUID
    private let gate: AgentWorkflowInputGate
    private let provider: (String) -> (any AgentPromptProviding)?
    private let capture: (String) async throws -> AgentPromptAction.Snapshot?
    private let validate: (AgentWorkflowInstance) async throws -> Void
    private let send: (AgentPromptAction, AgentPromptAction.Snapshot, AgentWorkflowInputGate.Claim, @escaping AgentPromptAction.CheckWrite) async throws -> Void
    private let onFailure: (Error) -> Void
    private let timeout: Duration
    private let pollInterval: Duration
    private var tasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]

    init(
        hostID: UUID, gate: AgentWorkflowInputGate,
        timeout: Duration = .seconds(60), pollInterval: Duration = .milliseconds(200),
        provider: @escaping (String) -> (any AgentPromptProviding)?,
        capture: @escaping (String) async throws -> AgentPromptAction.Snapshot?,
        validate: @escaping (AgentWorkflowInstance) async throws -> Void,
        send: @escaping (AgentPromptAction, AgentPromptAction.Snapshot, AgentWorkflowInputGate.Claim, @escaping AgentPromptAction.CheckWrite) async throws -> Void,
        onFailure: @escaping (Error) -> Void
    ) {
        self.hostID = hostID
        self.gate = gate
        self.provider = provider
        self.capture = capture
        self.validate = validate
        self.send = send
        self.onFailure = onFailure
        self.timeout = timeout
        self.pollInterval = pollInterval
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
                original.workspacePane.isSamePane(as: workspace), original.workingDirectory == directory,
                original.processRuntimeID == previousRuntime, original.pluginID == pluginID else { return }
        }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let checkWrite: AgentPromptAction.CheckWrite = {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw CancellationError() }
        }
        let captureStartup: @MainActor @Sendable () async throws -> AgentPromptAction.Snapshot? = { [self] in
            try checkWrite()
            let snapshot = try await self.capture(claim.paneID)
            try checkWrite()
            if let snapshot, let workflow = self.provider(snapshot.binding.pluginID) as? any AgentWorkflowProviding {
                let state = AgentWorkflowComposerInspection.inspect(snapshot.terminal, composer: workflow.workflowComposer).readiness
                if [.ready, .draft, .awaitingHuman].contains(state) {
                    throw CancellationError()
                }
            }
            return snapshot
        }
        var expected: AgentWorkflowInstance?
        var pending: Set<AgentPromptAction> = [.skipUpdate, .skipFeedback]
        if folderTrust != nil {
            pending.insert(.trustFolder)
        }
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            try gate.validate(claim)
            do {
                if let snapshot = try await captureStartup() {
                    guard
                        snapshot.binding.paneID == claim.paneID, snapshot.binding.workspacePane.isSamePane(as: workspace),
                        pluginID == nil || snapshot.binding.pluginID == pluginID,
                        snapshot.directory.utf8.elementsEqual(directory.utf8),
                        snapshot.binding.runtimeID != previousRuntime,
                        let processID = Int32(snapshot.binding.processID),
                        let provider = provider(snapshot.binding.pluginID) else { return }
                    if expected == nil {
                        expected = .init(
                            hostID: hostID, pluginID: snapshot.binding.pluginID, processID: processID,
                            processRuntimeID: snapshot.binding.runtimeID, workspacePane: workspace, paneID: claim.paneID,
                            conversationID: folderTrust?.original.conversationID ?? "", displayName: "", workingDirectory: directory, capabilities: nil, readiness: .unavailable
                        )
                    }
                    guard let expected, snapshot.binding.matches(expected) else { return }
                    try await validate(expected)
                    if
                        let handled = try await AgentPromptAction.handleIfPresent(
                            original: expected, provider: provider, pending: pending, resuming: false,
                            initial: snapshot, authorizeFolder: folderTrust?.authorize,
                            gate: gate, claim: claim, validate: {
                                try checkWrite()
                                try await self.validate(expected)
                                try checkWrite()
                            },
                            capture: { try await captureStartup() },
                            send: { action, current, claim, _ in
                                try checkWrite()
                                try await self.send(action, current, claim) {
                                    try checkWrite()
                                    if action == .trustFolder {
                                        try folderTrust?.checkWrite(current.binding)
                                    }
                                }
                            }
                        ) {
                        pending.remove(handled)
                        if pending.isEmpty {
                            return
                        }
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
