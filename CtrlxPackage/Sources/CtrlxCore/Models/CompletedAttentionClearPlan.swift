import CtrlxNetworking
import Foundation
import Observation

/// Snapshot of everything currently shown in the bell's `Completed` section,
/// grouped per Host so Mac and iOS execute identical bulk-read semantics.
public struct CompletedAttentionClearPlan: Equatable, Sendable {
    public struct AgentPaneTarget: Equatable, Sendable {
        public let paneId: String
        public let workspaceIdentity: WorkspacePaneIdentity?
        public let conditionalMarkHandled: MarkHandled?
        public let completionTurn: PluginWorkflowTurn?
        public let completionID: UUID?

        public init(
            paneId: String,
            workspaceIdentity: WorkspacePaneIdentity?,
            conditionalMarkHandled: MarkHandled?,
            completionTurn: PluginWorkflowTurn? = nil,
            completionID: UUID? = nil
        ) {
            self.paneId = paneId
            self.workspaceIdentity = workspaceIdentity
            self.conditionalMarkHandled = conditionalMarkHandled
            self.completionTurn = completionTurn
            self.completionID = completionID
        }

        public func isSameCompletionEvent(as pane: PaneState) -> Bool {
            if let completionID {
                return pane.agentSession?.completionID == completionID
            }
            if let completionTurn {
                return pane.agentSession?.completionTurn == completionTurn
            }
            return pane.agentSession?.completionID == nil && pane.agentSession?.completionTurn == nil
        }

        public func markHandledCommand(
            supportsConditionalMarkHandled: Bool,
            supportsCompletionID: Bool
        ) -> MarkHandled? {
            if supportsCompletionID {
                // Modern Host: `completionID` uniquely identifies one Host-stamped
                // `.doneWorking` transition across all plugins (including turn-less
                // OMP) and is unaffected by incremental vs snapshot `claudeSessionID`
                // skew during conversation switches.
                if let completionID {
                    return MarkHandled(
                        expectedCompletionID: completionID,
                        completedAttentionOnly: true
                    )
                }
                if supportsConditionalMarkHandled, let conditional = conditionalMarkHandled {
                    return MarkHandled(
                        expectedInstance: conditional.expectedInstance,
                        expectedCompletion: conditional.expectedCompletion,
                        expectedCompletionID: nil,
                        completedAttentionOnly: true
                    )
                }
                // Modern Host without verifiable completion identity: refuse
                // unconditional clear so an in-flight new reply cannot be lost.
                return nil
            }
            if supportsConditionalMarkHandled, let conditional = conditionalMarkHandled {
                return MarkHandled(
                    expectedInstance: conditional.expectedInstance,
                    expectedCompletion: conditional.expectedCompletion,
                    expectedCompletionID: nil,
                    completedAttentionOnly: true
                )
            }
            // Older Host fallback per user ruling (P2-3).
            return MarkHandled(completedAttentionOnly: true)
        }

        public static func make(pane: PaneState, hostID: UUID?) -> Self {
            let completionTurn = pane.agentSession?.completionTurn
            let completionID = pane.agentSession?.completionID
            let conditional: MarkHandled?
            if
                let hostID,
                let workspaceIdentity = pane.workspaceIdentity,
                let session = pane.agentSession,
                !session.pluginID.isEmpty,
                let conversationID = pane.claudeSessionID,
                !conversationID.isEmpty,
                let completionTurn,
                !completionTurn.nativeTurnID.isEmpty,
                !completionTurn.transcriptPath.isEmpty {
                let instance = AgentWorkflowInstance(
                    hostID: hostID,
                    pluginID: session.pluginID,
                    processID: 0,
                    processRuntimeID: session.processRuntimeID ?? "",
                    workspacePane: workspaceIdentity,
                    paneID: pane.paneId,
                    conversationID: conversationID,
                    displayName: pane.windowName.isEmpty ? pane.sessionName : pane.windowName,
                    workingDirectory: pane.currentPath ?? "",
                    capabilities: nil,
                    readiness: .ready
                )
                conditional = MarkHandled(
                    expectedInstance: instance,
                    expectedCompletion: completionTurn,
                    expectedCompletionID: completionID,
                    completedAttentionOnly: true
                )
            } else {
                conditional = nil
            }
            return Self(
                paneId: pane.paneId,
                workspaceIdentity: pane.workspaceIdentity,
                conditionalMarkHandled: conditional,
                completionTurn: completionTurn,
                completionID: completionID
            )
        }
    }

    public struct HostTarget: Equatable, Sendable {
        public let pairID: String
        public let hostName: String
        public let hostID: UUID?
        public let hasUnreadCompletedWorkflows: Bool
        public let workflowWatermark: UInt64?
        public let visibleWorkflowTargets: [AgentWorkflowNotificationTarget]
        public let hasHiddenWorkflowOverflow: Bool
        public let completedAgentPanes: [AgentPaneTarget]

        public var isEmpty: Bool {
            !hasUnreadCompletedWorkflows && completedAgentPanes.isEmpty
        }

        public init(
            pairID: String,
            hostName: String,
            hostID: UUID?,
            hasUnreadCompletedWorkflows: Bool,
            workflowWatermark: UInt64?,
            visibleWorkflowTargets: [AgentWorkflowNotificationTarget],
            hasHiddenWorkflowOverflow: Bool,
            completedAgentPanes: [AgentPaneTarget]
        ) {
            self.pairID = pairID
            self.hostName = hostName
            self.hostID = hostID
            self.hasUnreadCompletedWorkflows = hasUnreadCompletedWorkflows
            self.workflowWatermark = workflowWatermark
            self.visibleWorkflowTargets = visibleWorkflowTargets
            self.hasHiddenWorkflowOverflow = hasHiddenWorkflowOverflow
            self.completedAgentPanes = completedAgentPanes
        }
    }

    public let hosts: [HostTarget]

    public var isEmpty: Bool {
        hosts.isEmpty
    }

    public init(hosts: [HostTarget]) {
        self.hosts = hosts.filter { !$0.isEmpty }
    }

    public static func hostTarget(
        pairID: String,
        hostName: String,
        hostID: UUID? = nil,
        panes: [PaneState],
        completedWorkflows: [AgentWorkflowCompletedAlert] = [],
        totalCompletedWorkflowCount: Int? = nil,
        completedWorkflowWatermark: UInt64? = nil
    ) -> HostTarget? {
        let pendingPanes = panes.pendingAttentionPanes
        let representedRunIDs = Set(pendingPanes.filter(\.showsWorkflowAttention).compactMap { $0.workflow?.runID })
        let (eligibleWorkflows, excludedCount) = completedWorkflows.partitionedCompletedWorkflowAlerts(
            excludingRunIDs: representedRunIDs
        )
        let visibleWorkflows = Array(eligibleWorkflows.prefix(AgentWorkflowCompletedAlert.maximumSnapshotItems))
        let effectiveTotal = max(
            eligibleWorkflows.count,
            max(0, (totalCompletedWorkflowCount ?? eligibleWorkflows.count) - excludedCount)
        )
        let resolvedHostID = hostID ?? visibleWorkflows.first?.target.hostID
        let completedAgentPanes = pendingPanes
            .filter(\.isCompletedAgentAttention)
            .sorted {
                ($0.sessionName, $0.windowIndex, $0.paneIndex, $0.paneId)
                    < ($1.sessionName, $1.windowIndex, $1.paneIndex, $1.paneId)
            }
            .map { AgentPaneTarget.make(pane: $0, hostID: resolvedHostID) }
        let target = HostTarget(
            pairID: pairID,
            hostName: hostName,
            hostID: resolvedHostID,
            hasUnreadCompletedWorkflows: effectiveTotal > 0,
            workflowWatermark: effectiveTotal > 0 ? completedWorkflowWatermark : nil,
            visibleWorkflowTargets: visibleWorkflows.map(\.target),
            hasHiddenWorkflowOverflow: effectiveTotal > visibleWorkflows.count,
            completedAgentPanes: completedAgentPanes
        )
        return target.isEmpty ? nil : target
    }

    public static func remote(
        hosts: [PairedHost],
        paneStates: [PaneKey: PaneState],
        catalogs: [String: ViewerWorkspaceCatalog],
        completedWorkflows: [String: [AgentWorkflowCompletedAlert]] = [:],
        completedWorkflowCounts: [String: Int] = [:],
        completedWorkflowWatermarks: [String: UInt64] = [:]
    ) -> Self {
        let panesByHost = Dictionary(grouping: paneStates, by: \.key.pairId)
        let targets = hosts.compactMap { host in
            hostTarget(
                pairID: host.id,
                hostName: host.displayName(showUsername: host.hasDuplicateName(in: hosts)),
                hostID: catalogs[host.id]?.scope.hostID,
                panes: panesByHost[host.id, default: []].map(\.value),
                completedWorkflows: completedWorkflows[host.id] ?? [],
                totalCompletedWorkflowCount: completedWorkflowCounts[host.id],
                completedWorkflowWatermark: completedWorkflowWatermarks[host.id]
            )
        }
        return Self(hosts: targets)
    }
}

/// Abstracts one paired remote Host connection for executing `CompletedAttentionClearPlan`.
@MainActor
public struct CompletedAttentionRemoteHostClient {
    public let pairID: String
    public let hostName: String
    public let isHostConnected: @MainActor @Sendable () -> Bool
    public let hasReceivedSessionState: @MainActor @Sendable () -> Bool
    public let hostAgentWorkflowVersion: @MainActor @Sendable () -> Int?
    public let supportsAcknowledgeCompletedWorkflows: @MainActor @Sendable () -> Bool
    public let supportsConditionalMarkHandled: @MainActor @Sendable () -> Bool
    public let supportsWorkspaceInputIdentity: @MainActor @Sendable () -> Bool
    public let workspaceHostID: @MainActor @Sendable () -> UUID?
    public let paneBinding: @MainActor @Sendable (_ paneID: String) -> ViewerWorkspaceInputBinding
    public let currentPaneState: @MainActor @Sendable (_ paneID: String) -> PaneState?
    public let requestWorkflow: @MainActor @Sendable (_ operation: ManageAgentWorkflows.Operation, _ hostID: UUID?) async throws -> AgentWorkflowResponse
    public let sendMarkHandled: @MainActor @Sendable (_ command: MarkHandled, _ paneID: String, _ binding: ViewerWorkspaceInputBinding?) async -> Result<CommandResponseMessage, Error>
    public let applyLocalMarkHandled: @MainActor @Sendable (_ paneID: String, _ expectedWorkspacePane: WorkspacePaneIdentity?, _ completion: MarkHandled) -> Void

    public init(
        pairID: String,
        hostName: String,
        isHostConnected: @escaping @MainActor @Sendable () -> Bool,
        hasReceivedSessionState: @escaping @MainActor @Sendable () -> Bool,
        hostAgentWorkflowVersion: @escaping @MainActor @Sendable () -> Int?,
        supportsAcknowledgeCompletedWorkflows: @escaping @MainActor @Sendable () -> Bool,
        supportsConditionalMarkHandled: @escaping @MainActor @Sendable () -> Bool,
        supportsWorkspaceInputIdentity: @escaping @MainActor @Sendable () -> Bool,
        workspaceHostID: @escaping @MainActor @Sendable () -> UUID?,
        paneBinding: @escaping @MainActor @Sendable (_ paneID: String) -> ViewerWorkspaceInputBinding,
        currentPaneState: @escaping @MainActor @Sendable (_ paneID: String) -> PaneState?,
        requestWorkflow: @escaping @MainActor @Sendable (_ operation: ManageAgentWorkflows.Operation, _ hostID: UUID?) async throws -> AgentWorkflowResponse,
        sendMarkHandled: @escaping @MainActor @Sendable (_ command: MarkHandled, _ paneID: String, _ binding: ViewerWorkspaceInputBinding?) async -> Result<CommandResponseMessage, Error>,
        applyLocalMarkHandled: @escaping @MainActor @Sendable (_ paneID: String, _ expectedWorkspacePane: WorkspacePaneIdentity?, _ completion: MarkHandled) -> Void
    ) {
        self.pairID = pairID
        self.hostName = hostName
        self.isHostConnected = isHostConnected
        self.hasReceivedSessionState = hasReceivedSessionState
        self.hostAgentWorkflowVersion = hostAgentWorkflowVersion
        self.supportsAcknowledgeCompletedWorkflows = supportsAcknowledgeCompletedWorkflows
        self.supportsConditionalMarkHandled = supportsConditionalMarkHandled
        self.supportsWorkspaceInputIdentity = supportsWorkspaceInputIdentity
        self.workspaceHostID = workspaceHostID
        self.paneBinding = paneBinding
        self.currentPaneState = currentPaneState
        self.requestWorkflow = requestWorkflow
        self.sendMarkHandled = sendMarkHandled
        self.applyLocalMarkHandled = applyLocalMarkHandled
    }

    public static func live(
        host: PairedHost,
        manager: ViewerConnectionManager?,
        roomStore: RoomStore?
    ) -> Self {
        let endpoint = AgentWorkflowEndpoint.remote(host, manager: manager)
        return Self(
            pairID: host.id,
            hostName: host.displayName,
            isHostConnected: { manager?.connection(for: host.id)?.isHostConnected == true },
            hasReceivedSessionState: { manager?.connection(for: host.id)?.relayClient.hasReceivedSessionState == true },
            hostAgentWorkflowVersion: { manager?.connection(for: host.id)?.relayClient.hostAgentWorkflowVersion },
            supportsAcknowledgeCompletedWorkflows: { manager?.connection(for: host.id)?.relayClient.hostSupportsAcknowledgeCompletedWorkflows == true },
            supportsConditionalMarkHandled: { manager?.connection(for: host.id)?.relayClient.workspaceInputState.supportsConditionalMarkHandled == true },
            supportsWorkspaceInputIdentity: { manager?.connection(for: host.id)?.relayClient.workspaceInputState.supportsIdentity == true },
            workspaceHostID: {
                manager?.connection(for: host.id)?.relayClient.workspaceInputState.catalog?.scope.hostID
                    ?? roomStore?.workspaceCatalogsByHost[host.id]?.scope.hostID
            },
            paneBinding: { paneID in
                manager?.connection(for: host.id)?.relayClient.workspaceInputState.binding(paneID: paneID) ?? .unavailable
            },
            currentPaneState: { paneID in
                roomStore?.paneState(for: paneID, hostId: host.id)
            },
            requestWorkflow: { operation, hostID in
                try await endpoint.request(operation, hostID: hostID)
            },
            sendMarkHandled: { command, paneID, binding in
                guard let connection = manager?.connection(for: host.id) else {
                    return .failure(ViewerRelayClientError.notConnected)
                }
                return await connection.sendCommand(command, paneId: paneID, inputBinding: binding)
            },
            applyLocalMarkHandled: { paneID, expectedWorkspacePane, completion in
                roomStore?.markRoomHandled(
                    paneId: paneID,
                    hostId: host.id,
                    expectedWorkspacePane: expectedWorkspacePane,
                    completion: completion
                )
            }
        )
    }
}

/// Shared remote execution logic for clearing a Host's `Completed` bell items
/// with monotonic workflow watermarks, legacy per-item fallback, and conditional
/// or legacy Agent tab acknowledgement.
@MainActor
public enum CompletedAttentionClearExecutor {
    public static func clearRemoteHost(
        _ target: CompletedAttentionClearPlan.HostTarget,
        client: CompletedAttentionRemoteHostClient
    ) async -> [String] {
        guard client.isHostConnected() else {
            return ["\(target.hostName) is offline."]
        }
        guard client.hasReceivedSessionState() else {
            return ["Waiting for \(target.hostName) to finish syncing."]
        }
        var errors: [String] = []
        if target.hasUnreadCompletedWorkflows {
            errors.append(contentsOf: await clearRemoteWorkflows(target, client: client))
        }
        if !target.completedAgentPanes.isEmpty {
            errors.append(contentsOf: await clearRemoteAgentPanes(target, client: client))
        }
        return errors
    }

    private static func clearRemoteWorkflows(
        _ target: CompletedAttentionClearPlan.HostTarget,
        client: CompletedAttentionRemoteHostClient
    ) async -> [String] {
        guard client.hostAgentWorkflowVersion() == AgentWorkflowWire.version else {
            return ["Update \(target.hostName) to clear completed workflows."]
        }
        if client.supportsAcknowledgeCompletedWorkflows(), let watermark = target.workflowWatermark {
            do {
                var resolvedHostID = target.hostID ?? client.workspaceHostID()
                if resolvedHostID == nil {
                    let runsResponse = try await client.requestWorkflow(.runs(offset: 0), nil)
                    resolvedHostID = runsResponse.hostID
                }
                _ = try await client.requestWorkflow(
                    .acknowledgeCompletedNotifications(upToSequence: watermark),
                    resolvedHostID
                )
                return []
            } catch {
                return ["\(target.hostName): \(error.localizedDescription)"]
            }
        }
        var errors: [String] = []
        var firstError: String?
        for workflowTarget in target.visibleWorkflowTargets {
            guard client.isHostConnected() else {
                firstError = firstError ?? "\(target.hostName) disconnected before all completed workflows were cleared."
                break
            }
            do {
                _ = try await client.requestWorkflow(
                    .acknowledgeNotification(runID: workflowTarget.runID, eventID: workflowTarget.eventID),
                    workflowTarget.hostID
                )
            } catch {
                if firstError == nil {
                    firstError = "\(target.hostName): \(error.localizedDescription)"
                }
            }
        }
        if let firstError {
            errors.append(firstError)
        }
        if target.hasHiddenWorkflowOverflow {
            errors.append("Update \(target.hostName) to clear remaining completed workflows.")
        }
        return errors
    }

    private static func clearRemoteAgentPanes(
        _ target: CompletedAttentionClearPlan.HostTarget,
        client: CompletedAttentionRemoteHostClient
    ) async -> [String] {
        var firstError: String?
        for paneTarget in target.completedAgentPanes {
            guard client.isHostConnected() else {
                firstError = firstError ?? "\(target.hostName) disconnected before all completed tabs were cleared."
                break
            }
            guard let currentPane = client.currentPaneState(paneTarget.paneId) else {
                continue
            }
            if let expectedIdentity = paneTarget.workspaceIdentity, currentPane.workspaceIdentity?.isSamePane(as: expectedIdentity) != true {
                continue
            }
            guard paneTarget.isSameCompletionEvent(as: currentPane), currentPane.isCompletedAgentAttention else {
                continue
            }
            let resolvedHostID = target.hostID ?? client.workspaceHostID()
            // Rebuild from the latest verified `currentPane` while staying bound
            // to the same completion event so a mid-clear snapshot refreshing
            // `claudeSessionID` after a conversation switch never causes a silent skip.
            let effectiveTarget = CompletedAttentionClearPlan.AgentPaneTarget.make(
                pane: currentPane,
                hostID: resolvedHostID
            )
            let supportsConditional = client.supportsConditionalMarkHandled()
            let supportsCompletionID = client.supportsAcknowledgeCompletedWorkflows()
            guard
                let command = effectiveTarget.markHandledCommand(
                    supportsConditionalMarkHandled: supportsConditional,
                    supportsCompletionID: supportsCompletionID
                ),
                command.matches(currentPane) else {
                if firstError == nil {
                    firstError = "\(target.hostName): Some completed tabs could not be verified yet. Try again after the workspace refreshes."
                }
                continue
            }
            let binding: ViewerWorkspaceInputBinding?
            if client.supportsWorkspaceInputIdentity() {
                let currentBinding = client.paneBinding(paneTarget.paneId)
                if
                    let expectedIdentity = paneTarget.workspaceIdentity,
                    let hostID = resolvedHostID {
                    let expectedBinding = ViewerWorkspaceInputBinding.pane(
                        pairID: target.pairID,
                        hostID: hostID,
                        identity: expectedIdentity
                    )
                    guard (try? expectedBinding.expectedPane(current: currentBinding)) != nil else {
                        if firstError == nil {
                            firstError = "\(target.hostName): Some completed tabs could not be verified yet. Try again after the workspace refreshes."
                        }
                        continue
                    }
                    binding = expectedBinding
                } else if case .unavailable = currentBinding {
                    if firstError == nil {
                        firstError = "\(target.hostName): Some completed tabs could not be verified yet. Try again after the workspace refreshes."
                    }
                    continue
                } else {
                    binding = nil
                }
            } else {
                binding = .legacy(pairID: target.pairID)
            }
            let result = await client.sendMarkHandled(command, paneTarget.paneId, binding)
            switch result {
            case .success:
                client.applyLocalMarkHandled(paneTarget.paneId, paneTarget.workspaceIdentity, command)
            case let .failure(error):
                if firstError == nil {
                    firstError = "\(target.hostName): \(error.localizedDescription)"
                }
            }
        }
        return firstError.map { [$0] } ?? []
    }
}

/// Long-lived controller owned by Mac `AppCoordinator` and iOS `MainView` so
/// dismissing the bell popover or sheet does not cancel in-flight clears.
@Observable
@MainActor
final public class CompletedAttentionClearController {
    public private(set) var isClearing = false
    public var errorMessage: String?
    @ObservationIgnored private var activeTask: Task<Void, Never>?

    public init() { }

    public func clear(
        plan: CompletedAttentionClearPlan,
        executeHost: @escaping @MainActor @Sendable (CompletedAttentionClearPlan.HostTarget) async -> [String]
    ) {
        guard !isClearing, !plan.isEmpty else { return }
        isClearing = true
        errorMessage = nil
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.run(plan: plan, executeHost: executeHost)
        }
    }

    public func clearAndWait(
        plan: CompletedAttentionClearPlan,
        executeHost: @escaping @MainActor @Sendable (CompletedAttentionClearPlan.HostTarget) async -> [String]
    ) async {
        guard !isClearing, !plan.isEmpty else { return }
        isClearing = true
        errorMessage = nil
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.run(plan: plan, executeHost: executeHost)
        }
        activeTask = task
        await task.value
    }

    public func dismissError() {
        errorMessage = nil
    }

    public func cancel() {
        activeTask?.cancel()
        activeTask = nil
        isClearing = false
    }

    private func run(
        plan: CompletedAttentionClearPlan,
        executeHost: @escaping @MainActor @Sendable (CompletedAttentionClearPlan.HostTarget) async -> [String]
    ) async {
        var errorsByIndex: [Int: [String]] = [:]
        await withTaskGroup(of: (Int, [String]).self) { group in
            for (index, target) in plan.hosts.enumerated() {
                group.addTask {
                    let errors = await executeHost(target)
                    return (index, errors)
                }
            }
            for await (index, errors) in group where !errors.isEmpty {
                errorsByIndex[index] = errors
            }
        }
        guard !Task.isCancelled else {
            isClearing = false
            activeTask = nil
            return
        }
        var seen: Set<String> = []
        let orderedErrors = errorsByIndex.keys.sorted().flatMap { errorsByIndex[$0] ?? [] }.filter {
            seen.insert($0).inserted
        }
        errorMessage = orderedErrors.isEmpty ? nil : orderedErrors.joined(separator: "\n")
        isClearing = false
        activeTask = nil
    }
}
