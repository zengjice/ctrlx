import Foundation

public enum AgentWorkflowWire {
    public static let version = 16
    public static let roomWorkflowVersion = 1
    public static let enhancementsVersion = 1
    public static let acceptanceVersion = 1
    public static let maximumEncodedBytes = 256 * 1_024
    public static let imageEncodedBytes = 576 * 1_024
    public static let maximumDefinitionBytes = 128 * 1_024
    public static let maximumNodes = 32
    public static let maximumNameBytes = 256
    public static let maximumPageItems = 160
    public static let textPageBytes = 32 * 1_024
    // Base64 plus JSON slash escaping still fits maximumEncodedBytes.
    public static let attachmentChunkBytes = 64 * 1_024
    public static let maximumAttachments = 32
    public static let maximumContentBytes = 2 * 1_024 * 1_024

    /// Automatic labels must fit the wire limit without splitting a UTF-8 scalar.
    public static func boundedName(_ name: String) -> String {
        var bytes = 0
        let scalars = name.unicodeScalars.prefix { scalar in
            bytes += scalar.utf8.count
            return bytes <= maximumNameBytes
        }
        return String(String.UnicodeScalarView(scalars))
    }

    public static func validate(_ definition: AgentWorkflowDefinition, allowsCrossHost: Bool = false) throws {
        try definition.validate(allowsCrossHost: allowsCrossHost)
        let tags = definition.tags ?? []
        guard
            tags.count <= 8, Set(tags.map { $0.lowercased() }).count == tags.count,
            tags.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 32 && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) else {
            throw AgentWorkflowError("Use up to 8 distinct tags, each up to 32 UTF-8 bytes, without blank tags or control characters.")
        }
        guard
            definition.nodes.count <= maximumNodes,
            definition.agents.count <= maximumNodes,
            definition.name.utf8.count <= maximumNameBytes,
            definition.nodes.allSatisfy({ $0.name.utf8.count <= maximumNameBytes }),
            definition.agents.allSatisfy({ $0.name.utf8.count <= maximumNameBytes }),
            try JSONEncoder().encode(definition).count <= maximumDefinitionBytes else {
            throw AgentWorkflowError("Use at most 32 nodes, names up to 256 UTF-8 bytes, and a configuration up to 128 KiB. Import large content as attachments.")
        }
    }
}

public struct ManageAgentWorkflows: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public enum TextPart: String, Codable, Sendable { case input, result }

    public enum Operation: Codable, Equatable, Sendable {
        case catalog(offset: Int)
        case models(instanceID: UUID, refresh: Bool)
        case launchCatalog(pluginID: String?, providerID: String?, refresh: Bool, workingDirectory: String? = nil)
        case terminal(WorkspacePaneIdentity)
        case definitions(offset: Int)
        case definition(UUID)
        case save(AgentWorkflowDefinition, expectedRevision: Int?, clearWorkingDirectory: Bool? = nil)
        case deleteDefinition(UUID, expectedRevision: Int)
        case start(definitionID: UUID, expectedRevision: Int, requestID: UUID, authorizationExpiresAt: Date, initialInput: AgentWorkflowInput? = nil, roleBindings: [UUID: AgentWorkflowTarget]? = nil, roleLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]? = nil, notifyOnAgentCompletion: Bool? = nil, additionalAttachmentIDs: [UUID]? = nil, allowDirectoryMismatch: Bool? = nil, confirmedDirectoryFingerprint: String? = nil, presetOptions: AgentWorkflowPresetOptions? = nil, startRoomID: UUID? = nil)
        case runs(offset: Int)
        case run(UUID)
        case acknowledgeNotification(runID: UUID, eventID: UUID)
        case acknowledgeCompletedNotifications(upToSequence: UInt64)
        case runDefinition(UUID)
        case invocations(runID: UUID, offset: Int)
        case text(runID: UUID, invocationID: UUID, part: TextPart, offset: Int)
        case backgroundResult(runID: UUID, invocationID: UUID, offset: Int)
        case acceptBackgroundResult(
            runID: UUID,
            invocationID: UUID,
            expectedRevision: Int,
            sha256: String,
            expectedTurnID: String? = nil,
            confirmedLiveProcess: Bool? = nil,
            confirmedLaterConversation: Bool? = nil,
            confirmedUnrequestedCompletion: Bool? = nil
        )
        case retryUncertainStep(runID: UUID, invocationID: UUID, expectedRevision: Int)
        case latestReply(runID: UUID, invocationID: UUID, offset: Int)
        case acceptLatestReply(
            runID: UUID,
            invocationID: UUID,
            expectedRevision: Int,
            turnID: String,
            sha256: String,
            confirmedUnrequestedCompletion: Bool? = nil
        )
        case decideApproval(runID: UUID, invocationID: UUID, expectedRevision: Int, approve: Bool)
        case pause(UUID, expectedRevision: Int)
        case remindStep(runID: UUID, invocationID: UUID, expectedRevision: Int)
        case checkInStep(runID: UUID, invocationID: UUID, expectedRevision: Int)
        case resume(UUID, expectedRevision: Int, roundLimit: Int?)
        case renewAndResume(UUID, expectedRevision: Int, roundLimit: Int?, authorizationExpiresAt: Date)
        case end(UUID, expectedRevision: Int)
        case deleteRun(UUID, expectedRevision: Int)
        case attachments([UUID])
        case attachmentChunk(id: UUID, offset: Int)
        case uploadAttachment(AgentWorkflowAttachmentUpload)
        case discardAttachments([UUID])
        case linkConversion(sourceID: UUID, outputs: [AgentWorkflowConversionOutput])
        case roomCatalog(roomID: UUID)
        case remoteWorkflow(RemoteWorkflowRequest)
        case remoteLaunchModelCatalog(
            roomID: UUID,
            targetHostID: UUID,
            pluginID: String,
            providerID: String?,
            refresh: Bool,
            workingDirectory: String? = nil
        )
        case remoteInstanceModels(
            roomID: UUID,
            targetHostID: UUID,
            instanceID: UUID,
            refresh: Bool,
            expectedConversationID: String? = nil
        )

        public var isMutation: Bool {
            switch self {
            case .save,
                 .deleteDefinition,
                 .start,
                 .pause,
                 .remindStep,
                 .checkInStep,
                 .resume,
                 .acceptBackgroundResult,
                 .retryUncertainStep,
                 .acceptLatestReply,
                 .decideApproval,
                 .renewAndResume,
                 .end,
                 .deleteRun,
                 .acknowledgeNotification,
                 .acknowledgeCompletedNotifications,
                 .uploadAttachment,
                 .discardAttachments,
                 .linkConversion: true
            case let .remoteWorkflow(remote):
                remote.isMutation
            default: false
            }
        }

        public var requiresAcknowledgeCompletedCapability: Bool {
            if case .acknowledgeCompletedNotifications = self {
                return true
            }
            return false
        }

        public var requiresRoomWorkflowCapability: Bool {
            switch self {
            case .roomCatalog,
                 .remoteWorkflow,
                 .remoteLaunchModelCatalog,
                 .remoteInstanceModels:
                true
            case let .save(definition, _, _):
                definition.hasCrossHostBindings
            case let .start(_, _, _, _, _, _, _, _, _, _, _, _, startRoomID):
                startRoomID != nil
            default:
                false
            }
        }

        public func normalizingStartPresetOptions() throws -> Self {
            guard
                case let .start(
                    definitionID, expectedRevision, requestID, authorizationExpiresAt,
                    initialInput, roleBindings, roleLaunchSpecs, notifyOnAgentCompletion,
                    additionalAttachmentIDs, allowDirectoryMismatch, confirmedDirectoryFingerprint,
                    presetOptions, startRoomID
                ) = self,
                let scenario = AgentWorkflowScenario.builtIn(id: definitionID),
                let presetOptions else {
                return self
            }
            let normalized = try presetOptions.normalizedOrNil(for: scenario)
            return .start(
                definitionID: definitionID,
                expectedRevision: expectedRevision,
                requestID: requestID,
                authorizationExpiresAt: authorizationExpiresAt,
                initialInput: initialInput,
                roleBindings: roleBindings,
                roleLaunchSpecs: roleLaunchSpecs,
                notifyOnAgentCompletion: notifyOnAgentCompletion,
                additionalAttachmentIDs: additionalAttachmentIDs,
                allowDirectoryMismatch: allowDirectoryMismatch,
                confirmedDirectoryFingerprint: confirmedDirectoryFingerprint,
                presetOptions: normalized,
                startRoomID: startRoomID
            )
        }

        public var requiresPresetMaxRoundsCapability: Bool {
            guard
                case let .start(definitionID, _, _, _, _, _, _, _, _, _, _, presetOptions, _) = self,
                let presetOptions,
                presetOptions.maximumRounds != nil else {
                return false
            }
            if let scenario = AgentWorkflowScenario.builtIn(id: definitionID) {
                if let normalized = try? presetOptions.normalized(for: scenario) {
                    return normalized.maximumRounds != nil
                }
                return true
            }
            return true
        }

        public var requiresEnhancementsCapability: Bool {
            switch self {
            case let .save(definition, _, _):
                return definition.agentLaunchSpecs?.values.contains(where: \.usesEnhancementsFeature) == true
            case let .start(definitionID, _, _, _, _, _, roleLaunchSpecs, _, _, _, _, presetOptions, startRoomID):
                let effectivePresetOptions: AgentWorkflowPresetOptions?
                if let presetOptions, let scenario = AgentWorkflowScenario.builtIn(id: definitionID) {
                    if let normalized = try? presetOptions.normalized(for: scenario) {
                        effectivePresetOptions = normalized.isEmpty ? nil : normalized
                    } else {
                        effectivePresetOptions = presetOptions
                    }
                } else {
                    effectivePresetOptions = presetOptions?.isEmpty == false ? presetOptions : nil
                }
                return effectivePresetOptions != nil
                    || startRoomID != nil
                    || roleLaunchSpecs?.values.contains(where: \.usesEnhancementsFeature) == true
            case let .remoteWorkflow(remote):
                return remote.requiresEnhancementsCapability
            default:
                return false
            }
        }

        public var requiresAcceptanceCapability: Bool {
            switch self {
            case let .save(definition, _, _):
                definition.usesAcceptanceFeature
            case let .start(_, _, _, _, _, _, _, _, _, _, _, presetOptions, _):
                presetOptions?.acceptance == true
            case let .remoteWorkflow(remote):
                remote.requiresAcceptanceCapability
            default:
                false
            }
        }

        public var requiresRemoteWorkflowModelsCapability: Bool {
            switch self {
            case .remoteLaunchModelCatalog,
                 .remoteInstanceModels:
                true
            case let .remoteWorkflow(remote):
                remote.requiresRemoteModelsCapability
            default:
                false
            }
        }

        /// Fixed-shape read requests containing only fixed-size scalars (`UUID`,
        /// `Int`, closed enums), so encoded JSON is bounded to a few hundred bytes
        /// and callers can skip re-encoding solely to enforce the 256 KiB wire ceiling.
        public var isFixedSizeRead: Bool {
            switch self {
            case .catalog,
                 .definitions,
                 .definition,
                 .runs,
                 .run,
                 .runDefinition,
                 .invocations,
                 .text,
                 .backgroundResult,
                 .latestReply,
                 .attachmentChunk,
                 .roomCatalog: true
            case let .remoteWorkflow(remote):
                remote.isFixedSizeRead
            default: false
            }
        }
    }

    public let version: Int
    public let expectedHostID: UUID?
    public let roomWorkflowVersion: Int?
    public let workflowEnhancementsVersion: Int?
    public let workflowAcceptanceVersion: Int?
    public let operation: Operation

    public init(
        _ operation: Operation,
        expectedHostID: UUID? = nil,
        version: Int = AgentWorkflowWire.version,
        roomWorkflowVersion: Int? = nil,
        workflowEnhancementsVersion: Int? = AgentWorkflowWire.enhancementsVersion,
        workflowAcceptanceVersion: Int? = AgentWorkflowWire.acceptanceVersion
    ) {
        self.version = version
        self.expectedHostID = expectedHostID
        self.roomWorkflowVersion = roomWorkflowVersion
        self.workflowEnhancementsVersion = workflowEnhancementsVersion
        self.workflowAcceptanceVersion = workflowAcceptanceVersion
        self.operation = operation
    }

    public var commandType: CommandType {
        .manageAgentWorkflows(self)
    }

    public var maximumEncodedBytes: Int {
        if case .uploadAttachment(.image) = operation {
            return AgentWorkflowWire.imageEncodedBytes
        }
        return AgentWorkflowWire.maximumEncodedBytes
    }
}

public struct AgentWorkflowPage<Item: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    public let items: [Item]
    public let nextOffset: Int?

    public init(items: [Item], nextOffset: Int?) {
        self.items = items
        self.nextOffset = nextOffset
    }
}

public struct AgentWorkflowDefinitionSummary: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let revision: Int
    public let nodeCount: Int
    public let tags: [String]?
    public let scenarioID: String?
    /// Stable role bindings supplied by Host list requests; older Hosts omit them.
    public let agentIDs: [AgentID]?
    /// `true` for code-generated read-only built-in preset configurations.
    public let isBuiltIn: Bool?

    public var isReadOnlyBuiltIn: Bool {
        isBuiltIn == true
    }

    public init(_ definition: AgentWorkflowDefinition) {
        self.init(definition, includingAgents: false)
    }

    public init(_ definition: AgentWorkflowDefinition, includingAgents: Bool) {
        self.id = definition.id
        self.name = definition.name
        self.revision = definition.revision
        self.nodeCount = definition.nodes.count
        self.tags = definition.tags
        self.scenarioID = definition.template?.scenarioID
        self.agentIDs = includingAgents ? definition.agents.filter { definition.agentInstanceIDs.contains($0.id) }.compactMap { definition.agentTargets?[$0.id]?.agentID } : nil
        self.isBuiltIn = definition.isBuiltIn
    }
}

/// Host scheduling information for display only. Never written to the run ledger.
public struct AgentWorkflowRetryStatus: Codable, Equatable, Sendable {
    public let message: String
    public let notBefore: Date?

    public init(_ message: String, notBefore: Date? = nil) {
        self.message = message
        self.notBefore = notBefore
    }
}

public struct AgentWorkflowRunSummary: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let definitionID: UUID
    public let name: String
    public let revision: Int
    public let round: Int
    public let roundLimit: Int
    public let isLooping: Bool
    public let status: AgentWorkflowRunStatus
    public let issue: String?
    public let automaticRetry: AgentWorkflowRetryStatus?
    public let pendingApprovalID: UUID?
    public let blockedApprovedAction: Bool?
    public let awaitingStepCompletion: Bool?
    public let stalledStep: Bool?
    public let waitingForBackgroundWork: Bool?
    /// True while Host is automatically verifying and recovering this run after Host restart.
    public let isRestartRecovering: Bool?
    /// Names from this run's bindings; absent in summaries from older Hosts.
    public let agentNames: [String]?
    public let agentIDs: [AgentID]?
    /// Bounded verbatim prefix of the run's frozen initial task; omitted for start conflicts and older Hosts.
    public let initialTaskPreview: String?
    public let createdAt: Date
    public let authorizationExpiresAt: Date
    /// Logical Workspace Room ownership for this run (D1).
    public let roomID: UUID?
    /// Optional display-name snapshot of `roomID` for deleted/renamed Room fallback (AC2).
    public let roomName: String?
    /// `true` when this run involves remote Participant Hosts.
    public let isCrossHost: Bool?
    /// Number of auto-created roles configured for automatic close on run completion/end.
    public let autoRecycleRoleCount: Int?

    public init(_ run: AgentWorkflowRun) {
        self.init(run, includingAgents: false)
    }

    public init(
        _ run: AgentWorkflowRun,
        includingAgents: Bool,
        includingInitialTask: Bool = true,
        automaticRetry: AgentWorkflowRetryStatus? = nil,
        backgroundWaitingInvocationIDs: Set<UUID> = []
    ) {
        self.id = run.id
        self.definitionID = run.definition.id
        self.name = run.definition.name
        self.revision = run.revision
        self.round = run.round
        self.roundLimit = run.roundLimit
        self.isLooping = run.definition.loop != nil && !run.hasExitedLoop
        self.status = run.status
        self.issue = run.issue
        self.automaticRetry = automaticRetry
        self.pendingApprovalID = run.pendingApproval?.id
        self.blockedApprovedAction = run.hasBlockedApprovedAction ? true : nil
        self.awaitingStepCompletion = run.hasAwaitingStepCompletion ? true : nil
        self.stalledStep = run.hasStalledStep ? true : nil
        let isWaitingForBackground = [.running, .finishing].contains(run.status) && run.invocations.contains {
            $0.round == run.round
                && $0.status == .running
                && $0.stepTurn?.stopped != true
                && backgroundWaitingInvocationIDs.contains($0.id)
        }
        self.waitingForBackgroundWork = isWaitingForBackground ? true : nil
        self.isRestartRecovering = (run.status == .paused && run.restartRecoveryPending == true) ? true : nil
        let pendingAutoCreateNames = run.definition.agents.compactMap { role -> String? in
            guard
                run.definition.agentInstanceIDs.contains(role.id),
                run.definition.instance(for: role.id, in: run.instances) == nil,
                let spec = run.definition.agentLaunchSpecs?[role.id] else { return nil }
            return "\(role.name) (\(spec.pluginID))"
        }
        self.agentNames = run.instances.map(\.displayName) + pendingAutoCreateNames
        self.agentIDs = includingAgents ? run.instances.map(\.agentID) : nil
        self.initialTaskPreview = includingInitialTask ? NotificationContent.truncatedContext(run.definition.initialInput.text, maximumUTF8Bytes: 4 * 1_024) : nil
        self.createdAt = run.createdAt
        self.authorizationExpiresAt = run.authorizationExpiresAt
        self.roomID = run.effectiveRoomID
        self.roomName = run.roomName
        self.isCrossHost = run.isCrossHost ? true : nil
        let provisionedByRole = run.provisionedRoles ?? [:]
        var recycleRoleIDs: Set<UUID> = []
        for (roleID, record) in provisionedByRole where record.autoRecycle == true {
            recycleRoleIDs.insert(roleID)
        }
        for (roleID, spec) in run.definition.agentLaunchSpecs ?? [:] where provisionedByRole[roleID] == nil && spec.shouldAutoRecycle {
            recycleRoleIDs.insert(roleID)
        }
        self.autoRecycleRoleCount = recycleRoleIDs.isEmpty ? nil : recycleRoleIDs.count
    }
}

public struct AgentWorkflowInvocationSummary: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let nodeID: UUID
    public let round: Int
    public let status: AgentWorkflowInvocationStatus
    public let awaitingStepCompletion: Bool
    public let checkInCount: Int?
    public let lastCheckInAt: Date?
    public let checkInPending: Bool?
    public let stalledSince: Date?
    public let stallReason: String?
    public let waitingForBackgroundWork: Bool?
    public let completionRequested: Bool?
    public let acceptanceDecision: AgentWorkflowAcceptanceDecision?
    public let createdAt: Date
    public let completedAt: Date?
    public let operatorConfirmedAt: Date?
    public let issue: String?
    public let inputAttachmentIDs: [UUID]
    public let resultAttachmentIDs: [UUID]

    public init(_ invocation: AgentWorkflowInvocation) {
        self.init(invocation, waitingForBackgroundWork: false)
    }

    public init(_ invocation: AgentWorkflowInvocation, waitingForBackgroundWork: Bool) {
        self.id = invocation.id
        self.nodeID = invocation.nodeID
        self.round = invocation.round
        self.status = invocation.status
        self.awaitingStepCompletion = invocation.status == .running && invocation.stepTurn?.stopped == true && invocation.stepTurn?.completionRequested == false
        self.checkInCount = invocation.checkInCount
        self.lastCheckInAt = invocation.lastCheckInAt
        self.checkInPending = invocation.checkInPending
        self.stalledSince = invocation.stalledSince
        self.stallReason = invocation.stallReason
        self.waitingForBackgroundWork = (waitingForBackgroundWork && invocation.status == .running && invocation.stepTurn?.stopped != true) ? true : nil
        self.completionRequested = invocation.stepTurn?.completionRequested == true ? true : nil
        self.acceptanceDecision = invocation.acceptanceDecision
        self.createdAt = invocation.createdAt
        self.completedAt = invocation.result?.completedAt
        self.operatorConfirmedAt = invocation.result?.operatorConfirmedAt
        self.issue = invocation.issue
        self.inputAttachmentIDs = invocation.delivery.input.attachmentIDs
        self.resultAttachmentIDs = invocation.result?.attachmentIDs ?? []
    }
}

public struct AgentWorkflowRunState: Codable, Equatable, Sendable {
    public struct Node: Codable, Equatable, Identifiable, Sendable {
        public let id: UUID
        public let kind: AgentWorkflowNode.Kind
        public let name: String
        public let instance: AgentWorkflowInstance?
        public let upstreamIDs: [UUID]
        public let invocation: AgentWorkflowInvocationSummary?
        public let isSkipped: Bool
        public let waitsForLoopExit: Bool?
        public let participantName: String?
        public let modelSelection: AgentModelSelection?
        public let autoCreateSummary: String?
        public let requiresApproval: Bool?
        public let requiresAcceptanceDecision: Bool?
    }

    public struct AutoRecycleOutcome: Codable, Equatable, Identifiable, Sendable {
        public let roleID: UUID
        public let roleName: String
        public let status: AgentWorkflowProvisionedRole.RecycleStatus
        public let detail: String?

        public var id: UUID {
            roleID
        }

        public init(
            roleID: UUID,
            roleName: String,
            status: AgentWorkflowProvisionedRole.RecycleStatus,
            detail: String? = nil
        ) {
            self.roleID = roleID
            self.roleName = roleName
            self.status = status
            self.detail = detail
        }
    }

    public let summary: AgentWorkflowRunSummary
    public let nodes: [Node]
    public let finishRequest: AgentWorkflowFinishRequest?
    public let loopExitRequest: AgentWorkflowFinishRequest?
    public let hasExitedLoop: Bool?
    public var notification: AgentWorkflowNotification?
    public let approvals: [UUID: AgentWorkflowApproval]?
    /// Display names of participating Hosts for cross-Host Project workflows (so Viewers paired
    /// only to the Coordinator Host can still render clear Host badges for Participant Hosts).
    public var hostNamesByHostID: [UUID: String]?
    /// Auto-recycle outcomes for auto-created roles with `autoRecycle == true` after a run finishes.
    public var autoRecycleOutcomes: [AutoRecycleOutcome]?

    public init(
        _ run: AgentWorkflowRun,
        currentInstances: [AgentWorkflowInstance],
        automaticRetry: AgentWorkflowRetryStatus? = nil,
        backgroundWaitingInvocationIDs: Set<UUID> = []
    ) {
        let decisions = run.invocations.compactMap { call in call.approval.map { (call.id, $0) } }
        self.approvals = decisions.isEmpty ? nil : Dictionary(uniqueKeysWithValues: decisions)
        let activeBackgroundIDs = [.running, .finishing].contains(run.status) ? backgroundWaitingInvocationIDs : []
        self.summary = .init(
            run,
            includingAgents: false,
            automaticRetry: automaticRetry,
            backgroundWaitingInvocationIDs: activeBackgroundIDs
        )
        self.finishRequest = run.finishRequest
        self.loopExitRequest = run.loopExitRequest
        self.hasExitedLoop = run.hasExitedLoop ? true : nil
        let active = run.activeNodeIDs
        let afterLoop = run.definition.afterLoopNodeIDs
        self.nodes = run.definition.nodes.map { node in
            let bound = run.definition.instance(for: node.agentInstanceID, in: run.instances)
            let current = bound.flatMap { $0.agentID.resolve(in: currentInstances, identity: \.agentID).value }
            let invocation = run.invocations.last { $0.nodeID == node.id && $0.round == run.round }
            let waitsForExit = !run.status.isTerminal && !run.hasExitedLoop && afterLoop.contains(node.id)
            let autoCreateSummary: String? = if current == nil, bound == nil, let roleID = node.agentInstanceID, let spec = run.definition.agentLaunchSpecs?[roleID] {
                if run.provisionedRoles?[roleID]?.status == .launching {
                    "Launching \(spec.summaryText)…"
                } else {
                    "Auto-create · \(spec.summaryText)"
                }
            } else {
                nil
            }
            return Node(
                id: node.id, kind: node.kind, name: node.name, instance: current ?? bound,
                upstreamIDs: node.id == run.definition.entryNodeID(round: run.round) ? [] : run.definition.upstream(of: node.id).map(\.id),
                invocation: invocation.map { AgentWorkflowInvocationSummary($0, waitingForBackgroundWork: activeBackgroundIDs.contains($0.id)) },
                isSkipped: !active.contains(node.id) && invocation == nil && !afterLoop.contains(node.id),
                waitsForLoopExit: waitsForExit ? true : nil,
                participantName: (current ?? bound)?.displayName ?? node.agentInstanceID.flatMap { id in run.definition.agents.first { $0.id == id }?.name },
                modelSelection: node.modelSelection,
                autoCreateSummary: autoCreateSummary,
                requiresApproval: run.definition.requiresApproval(node.id) ? true : nil,
                requiresAcceptanceDecision: run.definition.isLoopReentrySource(node.id) ? true : nil
            )
        }
        if let provisionedRoles = run.provisionedRoles {
            let roleOrder = Dictionary(uniqueKeysWithValues: run.definition.agents.enumerated().map { ($1.id, $0) })
            let roleNames = Dictionary(uniqueKeysWithValues: run.definition.agents.map { ($0.id, $0.name) })
            let outcomes = provisionedRoles.values
                .filter { $0.autoRecycle == true && $0.recycleStatus != nil }
                .sorted { (roleOrder[$0.roleID] ?? Int.max) < (roleOrder[$1.roleID] ?? Int.max) }
                .compactMap { record -> AutoRecycleOutcome? in
                    guard let status = record.recycleStatus else { return nil }
                    return AutoRecycleOutcome(
                        roleID: record.roleID,
                        roleName: roleNames[record.roleID] ?? record.pluginID,
                        status: status,
                        detail: record.recycleDetail
                    )
                }
            self.autoRecycleOutcomes = outcomes.isEmpty ? nil : outcomes
        } else {
            self.autoRecycleOutcomes = nil
        }
    }
}

public struct AgentWorkflowTextPage: Codable, Equatable, Sendable {
    public let text: String
    public let nextOffset: Int?
    public let totalBytes: Int

    public init(text: String, nextOffset: Int?, totalBytes: Int) {
        self.text = text
        self.nextOffset = nextOffset
        self.totalBytes = totalBytes
    }
}

/// Identifies the exact saved reply reviewed by an operator, not a native final Stop.
public struct AgentWorkflowBackgroundResult: Codable, Equatable, Sendable {
    public let invocationID: UUID
    public let revision: Int
    public let sha256: String
    /// Native turn ID of the saved background reply. Absent on older Hosts.
    public let turnID: String?
    /// True when the original or emitting Agent process is still alive (idle) rather than confirmed exited.
    public let originalProcessStillRunning: Bool?
    /// True when later conversation turns exist after this saved background reply.
    public let hasLaterConversationTurns: Bool?
    /// True when this non-approval explicit step has not yet called `complete-step`.
    public let completionNotRequested: Bool?

    public init(
        invocationID: UUID,
        revision: Int,
        sha256: String,
        turnID: String? = nil,
        originalProcessStillRunning: Bool? = nil,
        hasLaterConversationTurns: Bool? = nil,
        completionNotRequested: Bool? = nil
    ) {
        self.invocationID = invocationID
        self.revision = revision
        self.sha256 = sha256
        self.turnID = turnID
        self.originalProcessStillRunning = originalProcessStillRunning
        self.hasLaterConversationTurns = hasLaterConversationTurns
        self.completionNotRequested = completionNotRequested
    }

    public var requiresElevatedConfirmation: Bool {
        originalProcessStillRunning == true
            || hasLaterConversationTurns == true
            || completionNotRequested == true
    }
}

/// Identifies a verified idle native completed reply reviewed by an operator when
/// no Stop hook settled the workflow invocation.
public struct AgentWorkflowLatestReply: Codable, Equatable, Sendable {
    public let invocationID: UUID
    public let revision: Int
    public let turnID: String
    public let isFollowUpTurn: Bool
    public let sha256: String
    /// True when this non-approval explicit step has not yet called `complete-step`.
    public let completionNotRequested: Bool?
    /// True when an unresolved background reply still exists for this step's prior turn.
    public let hasBackgroundReply: Bool?

    public init(
        invocationID: UUID,
        revision: Int,
        turnID: String,
        isFollowUpTurn: Bool,
        sha256: String,
        completionNotRequested: Bool? = nil,
        hasBackgroundReply: Bool? = nil
    ) {
        self.invocationID = invocationID
        self.revision = revision
        self.turnID = turnID
        self.isFollowUpTurn = isFollowUpTurn
        self.sha256 = sha256
        self.completionNotRequested = completionNotRequested
        self.hasBackgroundReply = hasBackgroundReply
    }
}

/// A Host decision made before creating a run, not a transport/response failure.
public struct AgentWorkflowStartRejection: Codable, Equatable, Sendable, LocalizedError {
    public struct Conflict: Codable, Equatable, Identifiable, Sendable {
        public let run: AgentWorkflowRunSummary
        public let agentNames: [String]
        public var id: UUID {
            run.id
        }

        public init(run: AgentWorkflowRunSummary, agentNames: [String]) {
            self.run = run
            self.agentNames = agentNames
        }
    }

    public let message: String
    public let conflicts: [Conflict]
    public let directoryMismatch: AgentWorkflowDirectoryCheck?
    public var errorDescription: String? {
        message
    }

    public init(_ message: String, conflicts: [Conflict] = [], directoryMismatch: AgentWorkflowDirectoryCheck? = nil) {
        self.message = message
        self.conflicts = conflicts
        self.directoryMismatch = directoryMismatch
    }
}

public struct AgentWorkflowResponse: Codable, Equatable, Sendable {
    public var version = AgentWorkflowWire.version
    public let hostID: UUID
    public var instances: AgentWorkflowPage<AgentWorkflowInstance>?
    public var definitions: AgentWorkflowPage<AgentWorkflowDefinitionSummary>?
    public var definition: AgentWorkflowDefinition?
    public var runs: AgentWorkflowPage<AgentWorkflowRunSummary>?
    public var run: AgentWorkflowRunState?
    public var startRejection: AgentWorkflowStartRejection?
    public var invocations: AgentWorkflowPage<AgentWorkflowInvocationSummary>?
    public var text: AgentWorkflowTextPage?
    /// Only these invocations advertise the operator background-result operations.
    public var backgroundResultInvocationIDs: [UUID]?
    public var backgroundResult: AgentWorkflowBackgroundResult?
    /// Invocations eligible for explicit operator mark-for-retry while paused.
    public var recoverableUncertainInvocationIDs: [UUID]?
    /// Invocations eligible for explicit operator latest-reply review while paused.
    public var latestReplyInvocationIDs: [UUID]?
    public var latestReply: AgentWorkflowLatestReply?
    public var attachments: [AgentWorkflowAttachment]?
    public var supportsAttachmentReading: Bool?
    public var supportsNotificationRead: Bool?
    public var acknowledgedNotificationCount: Int?
    public var attachmentChunk: AgentWorkflowAttachmentChunk?
    public var uploadedOffset: Int?
    public var modelSnapshot: AgentModelSnapshot?
    public var launchCatalog: AgentWorkflowLaunchCatalog?
    public var roomCatalog: AgentWorkflowRoomCatalog?
    public var remoteWorkflow: RemoteWorkflowResponse?

    public init(hostID: UUID) {
        self.hostID = hostID
    }
}

// MARK: - Cross-Host Room Workflow Protocol (roomWorkflowVersion = 1)

/// Aggregated cross-Host catalog returned by a Coordinator Host for a unified Workspace Room,
/// allowing even a mobile Viewer paired only with the Coordinator Host to inspect eligible
/// Room Agents across authorized Participant Hosts.
public struct AgentWorkflowRoomCatalog: Codable, Equatable, Sendable {
    public struct HostStatus: Codable, Equatable, Identifiable, Sendable {
        public let hostID: UUID
        public let hostName: String
        public let homeDirectory: String?
        public let isConnected: Bool
        public let isAuthorized: Bool
        public let issue: String?
        public let launchCatalog: AgentWorkflowLaunchCatalog?
        public let supportsRemoteModels: Bool?

        public var id: UUID {
            hostID
        }

        public init(
            hostID: UUID,
            hostName: String,
            homeDirectory: String? = nil,
            isConnected: Bool,
            isAuthorized: Bool,
            issue: String? = nil,
            launchCatalog: AgentWorkflowLaunchCatalog? = nil,
            supportsRemoteModels: Bool? = nil
        ) {
            self.hostID = hostID
            self.hostName = hostName
            self.homeDirectory = homeDirectory
            self.isConnected = isConnected
            self.isAuthorized = isAuthorized
            self.issue = issue
            self.launchCatalog = launchCatalog
            self.supportsRemoteModels = supportsRemoteModels
        }
    }

    public let roomID: UUID
    public let instances: [AgentWorkflowInstance]
    public let hosts: [HostStatus]

    public init(
        roomID: UUID,
        instances: [AgentWorkflowInstance],
        hosts: [HostStatus]
    ) {
        self.roomID = roomID
        self.instances = instances
        self.hosts = hosts
    }

    public var hostNamesByHostID: [UUID: String] {
        Dictionary(uniqueKeysWithValues: hosts.map { ($0.hostID, $0.hostName) })
    }

    public var homeDirectoriesByHostID: [UUID: String] {
        var result: [UUID: String] = [:]
        for host in hosts {
            if let home = host.homeDirectory, !home.isEmpty {
                result[host.hostID] = home
            }
        }
        return result
    }

    public var launchCatalogsByHostID: [UUID: AgentWorkflowLaunchCatalog] {
        var result: [UUID: AgentWorkflowLaunchCatalog] = [:]
        for host in hosts {
            if let catalog = host.launchCatalog {
                result[host.hostID] = catalog
            }
        }
        return result
    }

    public var hostStatusesByHostID: [UUID: HostStatus] {
        Dictionary(uniqueKeysWithValues: hosts.map { ($0.hostID, $0) })
    }

    public func hostStatus(for hostID: UUID) -> HostStatus? {
        hosts.first { $0.hostID == hostID }
    }
}

public struct RemoteWorkflowAttachmentChunkRequest: Codable, Equatable, Sendable {
    public let roomID: UUID
    public let runID: UUID
    public let invocationID: UUID
    public let attachment: AgentWorkflowAttachment
    public let offset: Int
    public let data: Data
    public let isLast: Bool

    public init(
        roomID: UUID,
        runID: UUID,
        invocationID: UUID,
        attachment: AgentWorkflowAttachment,
        offset: Int,
        data: Data,
        isLast: Bool
    ) {
        self.roomID = roomID
        self.runID = runID
        self.invocationID = invocationID
        self.attachment = attachment
        self.offset = offset
        self.data = data
        self.isLast = isLast
    }
}

public struct RemoteWorkflowDispatchRequest: Codable, Equatable, Sendable {
    public let roomID: UUID
    public let runID: UUID
    public let invocation: AgentWorkflowInvocation
    public let instance: AgentWorkflowInstance
    public let nodeName: String
    public let nodeCompletion: AgentWorkflowNode.Completion
    public let allowsFinish: Bool
    public let allowsLoopExit: Bool
    public let allowsLoopReentry: Bool?
    public let modelSelection: AgentModelSelection?
    public let authorizationExpiresAt: Date
    public let stagedAttachmentIDs: [UUID]?

    public init(
        roomID: UUID,
        runID: UUID,
        invocation: AgentWorkflowInvocation,
        instance: AgentWorkflowInstance,
        nodeName: String,
        nodeCompletion: AgentWorkflowNode.Completion,
        allowsFinish: Bool,
        allowsLoopExit: Bool,
        allowsLoopReentry: Bool? = nil,
        modelSelection: AgentModelSelection?,
        authorizationExpiresAt: Date,
        stagedAttachmentIDs: [UUID]? = nil
    ) {
        self.roomID = roomID
        self.runID = runID
        self.invocation = invocation
        self.instance = instance
        self.nodeName = nodeName
        self.nodeCompletion = nodeCompletion
        self.allowsFinish = allowsFinish
        self.allowsLoopExit = allowsLoopExit
        self.allowsLoopReentry = allowsLoopReentry
        self.modelSelection = modelSelection
        self.authorizationExpiresAt = authorizationExpiresAt
        self.stagedAttachmentIDs = stagedAttachmentIDs
    }
}

public enum RemoteWorkflowControlAction: Codable, Equatable, Sendable {
    case remindStep(prompt: String, expectedWorkingDirectory: String? = nil)
    case checkIn(prompt: String, expectedWorkingDirectory: String? = nil)
    case cancel
}

public struct RemoteWorkflowProvisionRequest: Codable, Equatable, Sendable {
    public let roomID: UUID
    public let runID: UUID
    public let roleID: UUID
    public let roleName: String
    public let spec: AgentWorkflowAgentLaunchSpec
    public let record: AgentWorkflowProvisionedRole
    public let authorizationExpiresAt: Date?
    public let resolvedWorkingDirectory: String?
    public let followedSession: AgentWorkflowSessionReference?
    /// Coordinator-resolved source Agent instance when `spec.effectiveMode == .fork`.
    public let forkSource: AgentWorkflowInstance?
    /// Start-time pinned source identity for `.agent(target)` (or bound `.role`) Fork verification.
    public let pinnedForkSource: AgentWorkflowPinnedForkSource?

    public init(
        roomID: UUID,
        runID: UUID,
        roleID: UUID,
        roleName: String,
        spec: AgentWorkflowAgentLaunchSpec,
        record: AgentWorkflowProvisionedRole,
        authorizationExpiresAt: Date? = nil,
        resolvedWorkingDirectory: String? = nil,
        followedSession: AgentWorkflowSessionReference? = nil,
        forkSource: AgentWorkflowInstance? = nil,
        pinnedForkSource: AgentWorkflowPinnedForkSource? = nil
    ) {
        self.roomID = roomID
        self.runID = runID
        self.roleID = roleID
        self.roleName = roleName
        self.spec = spec
        self.record = record
        self.authorizationExpiresAt = authorizationExpiresAt
        self.resolvedWorkingDirectory = resolvedWorkingDirectory
        self.followedSession = followedSession
        self.forkSource = forkSource
        self.pinnedForkSource = pinnedForkSource
    }
}

public struct RemoteWorkflowRecycleRequest: Codable, Equatable, Sendable {
    public let roomID: UUID
    public let runID: UUID
    public let roleID: UUID
    public let creationID: UUID
    public let paneID: String?
    public let serverID: String?
    public let expectedAgentID: AgentID?
    public let expectedProcessRuntimeID: String?
    public let expectedConversationID: String?
    public let humanTakenOver: Bool?
    public let startedAt: Date?

    public init(
        roomID: UUID,
        runID: UUID,
        roleID: UUID,
        creationID: UUID,
        paneID: String? = nil,
        serverID: String? = nil,
        expectedAgentID: AgentID? = nil,
        expectedProcessRuntimeID: String? = nil,
        expectedConversationID: String? = nil,
        humanTakenOver: Bool? = nil,
        startedAt: Date? = nil
    ) {
        self.roomID = roomID
        self.runID = runID
        self.roleID = roleID
        self.creationID = creationID
        self.paneID = paneID
        self.serverID = serverID
        self.expectedAgentID = expectedAgentID
        self.expectedProcessRuntimeID = expectedProcessRuntimeID
        self.expectedConversationID = expectedConversationID
        self.humanTakenOver = humanTakenOver
        self.startedAt = startedAt
    }
}

public enum RemoteWorkflowRecycleOutcome: Codable, Equatable, Sendable {
    case recycled(detail: String? = nil)
    case skipped(reason: String)
    case retryLater(reason: String)
}

public enum RemoteWorkflowRequest: Codable, Equatable, Sendable {
    case catalog(roomID: UUID, runID: UUID? = nil)
    case reserve(roomID: UUID, runID: UUID, agentIDs: [AgentID], authorizationExpiresAt: Date)
    case releaseReservation(runID: UUID)
    case stageAttachmentChunk(RemoteWorkflowAttachmentChunkRequest)
    case dispatchInvocation(RemoteWorkflowDispatchRequest)
    case invocationStatus(runID: UUID, invocationID: UUID)
    case invocationResultText(runID: UUID, invocationID: UUID, offset: Int)
    case controlInvocation(roomID: UUID, runID: UUID, invocationID: UUID, action: RemoteWorkflowControlAction)
    case provisionRole(RemoteWorkflowProvisionRequest)
    case recycleProvisionedRole(RemoteWorkflowRecycleRequest)
    case verifyCandidate(roomID: UUID, directory: String, manifestText: String)
    case launchModelCatalog(
        roomID: UUID,
        pluginID: String,
        providerID: String?,
        refresh: Bool,
        workingDirectory: String? = nil
    )
    case instanceModels(roomID: UUID, instance: AgentWorkflowInstance, refresh: Bool)

    public var isMutation: Bool {
        switch self {
        case .catalog,
             .invocationStatus,
             .invocationResultText,
             .verifyCandidate,
             .launchModelCatalog,
             .instanceModels:
            false
        case .reserve,
             .releaseReservation,
             .stageAttachmentChunk,
             .dispatchInvocation,
             .controlInvocation,
             .provisionRole,
             .recycleProvisionedRole:
            true
        }
    }

    public var isFixedSizeRead: Bool {
        switch self {
        case .catalog,
             .invocationStatus,
             .invocationResultText:
            true
        default:
            false
        }
    }

    public var requiresRemoteModelsCapability: Bool {
        switch self {
        case .launchModelCatalog,
             .instanceModels:
            true
        default:
            false
        }
    }

    public var requiresEnhancementsCapability: Bool {
        switch self {
        case .recycleProvisionedRole:
            true
        case let .provisionRole(request):
            request.spec.usesEnhancementsFeature
        default:
            false
        }
    }

    public var requiresAcceptanceCapability: Bool {
        switch self {
        case let .dispatchInvocation(request):
            request.allowsLoopReentry == true
        default:
            false
        }
    }
}

public struct RemoteWorkflowInvocationSnapshot: Codable, Equatable, Sendable {
    public let runID: UUID
    public let invocationID: UUID
    public let status: AgentWorkflowInvocationStatus
    public let instance: AgentWorkflowInstance
    public let nativeTurnID: String?
    public let transcriptPath: String?
    public let stepTurn: AgentWorkflowStepTurn?
    public let finishRequest: AgentWorkflowFinishRequest?
    public let loopExitRequest: AgentWorkflowFinishRequest?
    public let acceptanceDecision: AgentWorkflowAcceptanceDecision?
    public let hasAskedQuestion: Bool
    public let issue: String?
    public let resultCompletedAt: Date?
    public let resultTotalBytes: Int?
    public let inputNotWritten: Bool
    public let retryDeferred: Bool
    public let retryDeferredReadiness: AgentWorkflowReadiness?

    public init(
        runID: UUID,
        invocationID: UUID,
        status: AgentWorkflowInvocationStatus,
        instance: AgentWorkflowInstance,
        nativeTurnID: String? = nil,
        transcriptPath: String? = nil,
        stepTurn: AgentWorkflowStepTurn? = nil,
        finishRequest: AgentWorkflowFinishRequest? = nil,
        loopExitRequest: AgentWorkflowFinishRequest? = nil,
        acceptanceDecision: AgentWorkflowAcceptanceDecision? = nil,
        hasAskedQuestion: Bool = false,
        issue: String? = nil,
        resultCompletedAt: Date? = nil,
        resultTotalBytes: Int? = nil,
        inputNotWritten: Bool = false,
        retryDeferred: Bool = false,
        retryDeferredReadiness: AgentWorkflowReadiness? = nil
    ) {
        self.runID = runID
        self.invocationID = invocationID
        self.status = status
        self.instance = instance
        self.nativeTurnID = nativeTurnID
        self.transcriptPath = transcriptPath
        self.stepTurn = stepTurn
        self.finishRequest = finishRequest
        self.loopExitRequest = loopExitRequest
        self.acceptanceDecision = acceptanceDecision
        self.hasAskedQuestion = hasAskedQuestion
        self.issue = issue
        self.resultCompletedAt = resultCompletedAt
        self.resultTotalBytes = resultTotalBytes
        self.inputNotWritten = inputNotWritten
        self.retryDeferred = retryDeferred
        self.retryDeferredReadiness = retryDeferredReadiness
    }
}

public struct RemoteWorkflowResponse: Codable, Equatable, Sendable {
    public var instances: [AgentWorkflowInstance]?
    public var homeDirectory: String?
    public var launchCatalog: AgentWorkflowLaunchCatalog?
    public var reserved: Bool?
    public var invocation: RemoteWorkflowInvocationSnapshot?
    public var resultText: AgentWorkflowTextPage?
    public var provisionedInstance: AgentWorkflowInstance?
    public var launchedModelSelection: AgentModelSelection?
    public var verifiedCandidate: Bool?
    public var stagedAttachmentComplete: Bool?
    public var modelSnapshot: AgentModelSnapshot?
    public var supportsRemoteModels: Bool?
    public var recycleOutcome: RemoteWorkflowRecycleOutcome?
    public var forkRecoverySession: AgentWorkflowForkRecoverySession?
    public var forkRecoveryMessage: String?
    public var forkCopyBlockedReason: String?
    public var inputNotWrittenReason: String?

    public init(
        instances: [AgentWorkflowInstance]? = nil,
        homeDirectory: String? = nil,
        launchCatalog: AgentWorkflowLaunchCatalog? = nil,
        reserved: Bool? = nil,
        invocation: RemoteWorkflowInvocationSnapshot? = nil,
        resultText: AgentWorkflowTextPage? = nil,
        provisionedInstance: AgentWorkflowInstance? = nil,
        launchedModelSelection: AgentModelSelection? = nil,
        verifiedCandidate: Bool? = nil,
        stagedAttachmentComplete: Bool? = nil,
        modelSnapshot: AgentModelSnapshot? = nil,
        supportsRemoteModels: Bool? = nil,
        recycleOutcome: RemoteWorkflowRecycleOutcome? = nil,
        forkRecoverySession: AgentWorkflowForkRecoverySession? = nil,
        forkRecoveryMessage: String? = nil,
        forkCopyBlockedReason: String? = nil,
        inputNotWrittenReason: String? = nil
    ) {
        self.instances = instances
        self.homeDirectory = homeDirectory
        self.launchCatalog = launchCatalog
        self.reserved = reserved
        self.invocation = invocation
        self.resultText = resultText
        self.provisionedInstance = provisionedInstance
        self.launchedModelSelection = launchedModelSelection
        self.verifiedCandidate = verifiedCandidate
        self.stagedAttachmentComplete = stagedAttachmentComplete
        self.modelSnapshot = modelSnapshot
        self.supportsRemoteModels = supportsRemoteModels
        self.recycleOutcome = recycleOutcome
        self.forkRecoverySession = forkRecoverySession
        self.forkRecoveryMessage = forkRecoveryMessage
        self.forkCopyBlockedReason = forkCopyBlockedReason
        self.inputNotWrittenReason = inputNotWrittenReason
    }
}

/// Host launch metadata used by Mac/iOS editors and start sheets to preconfigure
/// runtime auto-created workflow roles without requiring a live Agent tab.
public struct AgentWorkflowLaunchCatalog: Codable, Equatable, Sendable {
    public struct Engine: Codable, Equatable, Identifiable, Sendable {
        public struct Provider: Codable, Equatable, Identifiable, Sendable {
            public let id: String
            public let name: String

            public init(id: String, name: String) {
                self.id = id
                self.name = name
            }
        }

        public let id: String
        public let name: String
        public let providers: [Provider]
        public let defaultProviderID: String?
        public let supportsLaunchModelSelection: Bool
        public let unavailableReason: String?
        public let supportsFork: Bool?
        public let supportsForkProviderOverride: Bool?
        public let supportsForkModelCustomization: Bool?
        public let forkRequiresCurrentDirectory: Bool?

        public init(
            id: String,
            name: String,
            providers: [Provider] = [],
            defaultProviderID: String? = nil,
            supportsLaunchModelSelection: Bool = false,
            unavailableReason: String? = nil,
            supportsFork: Bool? = nil,
            supportsForkProviderOverride: Bool? = nil,
            supportsForkModelCustomization: Bool? = nil,
            forkRequiresCurrentDirectory: Bool? = nil
        ) {
            self.id = id
            self.name = name
            self.providers = providers
            self.defaultProviderID = defaultProviderID
            self.supportsLaunchModelSelection = supportsLaunchModelSelection
            self.unavailableReason = unavailableReason
            self.supportsFork = supportsFork
            self.supportsForkProviderOverride = supportsForkProviderOverride
            self.supportsForkModelCustomization = supportsForkModelCustomization
            self.forkRequiresCurrentDirectory = forkRequiresCurrentDirectory
        }
    }

    public struct Session: Codable, Equatable, Identifiable, Sendable {
        public let name: String
        public let identity: WorkspacePaneIdentity
        public let directory: String
        public var id: UUID {
            identity.sessionID
        }

        public init(name: String, identity: WorkspacePaneIdentity, directory: String) {
            self.name = name
            self.identity = identity
            self.directory = directory
        }
    }

    public let engines: [Engine]
    public let sessions: [Session]
    public let models: [AgentModelOption]?
    public let modelsUnavailableReason: String?

    public init(
        engines: [Engine],
        sessions: [Session],
        models: [AgentModelOption]? = nil,
        modelsUnavailableReason: String? = nil
    ) {
        self.engines = engines
        self.sessions = sessions
        self.models = models
        self.modelsUnavailableReason = modelsUnavailableReason
    }
}

public struct AgentWorkflowAttachmentChunk: Codable, Equatable, Sendable {
    public let id: UUID
    public let offset: Int
    public let data: Data

    public init(id: UUID, offset: Int, data: Data) {
        self.id = id
        self.offset = offset
        self.data = data
    }
}
