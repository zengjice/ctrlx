import Foundation

public struct AgentWorkflowInput: Codable, Equatable, Sendable {
    public var text: String
    public var attachmentIDs: [UUID]

    public init(text: String = "", attachmentIDs: [UUID] = []) {
        self.text = text
        self.attachmentIDs = attachmentIDs
    }
}

public struct AgentWorkflowNode: Codable, Equatable, Identifiable, Sendable {
    public enum Completion: String, Codable, CaseIterable, Sendable {
        case replyEnded
        case explicit

        public var title: String {
            switch self {
            case .replyEnded: "When the reply ends"
            case .explicit: "When the Agent completes the step"
            }
        }
    }

    public enum Kind: String, Codable, Sendable { case agent, content, approval }
    public enum InitialTaskScope: String, Codable, CaseIterable, Sendable {
        case everyRound
        case firstRoundOnly

        public var title: String {
            switch self {
            case .everyRound: "Every round"
            case .firstRoundOnly: "First round only"
            }
        }
    }

    public enum InitialTask: String, Codable, CaseIterable, Sendable {
        case omit
        case text
        case textAndAttachments

        public var title: String {
            switch self {
            case .omit: "None"
            case .text: "Text only"
            case .textAndAttachments: "Text and attachments"
            }
        }
    }

    public let id: UUID
    public let kind: Kind
    public var name: String
    public var agentInstanceID: UUID?
    public var input: AgentWorkflowInput
    public var allowsFinish: Bool
    public var completion: Completion
    public var modelSelection: AgentModelSelection?
    /// Nil preserves the input policy of configurations saved before steps.
    public var initialTask: InitialTask?
    /// Nil preserves every-round initial task delivery for existing configurations.
    public var initialTaskScope: InitialTaskScope?
    public var requiresArtifacts: Bool?
    /// Keep the protected action paired when an editor rewires or removes steps.
    public var approvalID: UUID?

    public init(id: UUID = UUID(), name: String, approval: String, requiresArtifacts: Bool = false) {
        self.id = id
        self.name = name
        self.kind = .approval
        self.input = .init(text: approval)
        self.allowsFinish = false
        self.completion = .replyEnded
        self.initialTask = .omit
        self.requiresArtifacts = requiresArtifacts
    }

    public init(
        id: UUID = UUID(),
        name: String,
        agentInstanceID: UUID,
        input: AgentWorkflowInput = .init(),
        allowsFinish: Bool = false,
        initialTask: InitialTask? = nil,
        initialTaskScope: InitialTaskScope? = nil,
        completion: Completion = .replyEnded,
        modelSelection: AgentModelSelection? = nil
    ) {
        self.id = id
        self.kind = .agent
        self.name = name
        self.agentInstanceID = agentInstanceID
        self.input = input
        self.allowsFinish = allowsFinish
        self.completion = completion
        self.initialTask = initialTask
        self.initialTaskScope = initialTaskScope
        self.modelSelection = modelSelection
    }

    public init(id: UUID = UUID(), name: String, content: AgentWorkflowInput = .init(), initialTask: InitialTask? = nil, initialTaskScope: InitialTaskScope? = nil) {
        self.id = id
        self.kind = .content
        self.name = name
        self.agentInstanceID = nil
        self.input = content
        self.allowsFinish = false
        self.completion = .replyEnded
        self.initialTask = initialTask
        self.initialTaskScope = initialTaskScope
        self.modelSelection = nil
    }

    private enum CodingKeys: String, CodingKey { case id, kind, name, agentInstanceID, input, allowsFinish, initialTask, initialTaskScope, completion, modelSelection, requiresArtifacts, approvalID }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try values.decode(UUID.self, forKey: .id)
        self.kind = try values.decodeIfPresent(Kind.self, forKey: .kind) ?? .agent
        self.name = try values.decode(String.self, forKey: .name)
        self.agentInstanceID = try values.decodeIfPresent(UUID.self, forKey: .agentInstanceID)
        self.input = try values.decode(AgentWorkflowInput.self, forKey: .input)
        self.allowsFinish = try values.decode(Bool.self, forKey: .allowsFinish)
        self.completion = try values.decodeIfPresent(Completion.self, forKey: .completion) ?? .replyEnded
        self.initialTask = try values.decodeIfPresent(InitialTask.self, forKey: .initialTask)
        self.initialTaskScope = try values.decodeIfPresent(InitialTaskScope.self, forKey: .initialTaskScope)
        self.requiresArtifacts = try values.decodeIfPresent(Bool.self, forKey: .requiresArtifacts)
        self.approvalID = try values.decodeIfPresent(UUID.self, forKey: .approvalID)
        self.modelSelection = try values.decodeIfPresent(AgentModelSelection.self, forKey: .modelSelection)
    }
}

public struct AgentWorkflowParticipant: Codable, Equatable, Identifiable, Sendable {
    public var agentInstanceID: UUID
    public var name: String
    public var id: UUID {
        agentInstanceID
    }

    public init(agentInstanceID: UUID, name: String) {
        self.agentInstanceID = agentInstanceID
        self.name = name
    }
}

public struct AgentWorkflowEdge: Codable, Equatable, Hashable, Sendable {
    public var source: UUID
    public var target: UUID
    public var includesResult: Bool

    public init(source: UUID, target: UUID, includesResult: Bool = true) {
        self.source = source
        self.target = target
        self.includesResult = includesResult
    }

    private enum CodingKeys: String, CodingKey { case source, target, includesResult }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.source = try values.decode(UUID.self, forKey: .source)
        self.target = try values.decode(UUID.self, forKey: .target)
        self.includesResult = try values.decodeIfPresent(Bool.self, forKey: .includesResult) ?? true
    }
}

public struct AgentWorkflowLoop: Codable, Equatable, Sendable {
    public static let defaultMaximumRounds = 20
    public static let maximumAllowedRounds = Int(Int32.max)

    public var finalNodeID: UUID
    public var maximumRounds: Int
    public var entryNodeID: UUID?
    public var includesResult: Bool
    public var exitNodeID: UUID?
    /// Designated explicit-completion post-exit verification node authorized to return to
    /// `reentryTargetNodeID` within the same round when mandatory acceptance checks fail.
    public var reentrySourceNodeID: UUID?
    /// Loop-body node (strictly downstream of `loopExit.source`) scheduled in the same round
    /// when `reentrySourceNodeID` finishes with a `.returnToLoop` acceptance decision.
    public var reentryTargetNodeID: UUID?

    public init(
        finalNodeID: UUID,
        maximumRounds: Int = Self.defaultMaximumRounds,
        entryNodeID: UUID? = nil,
        includesResult: Bool = true,
        exitNodeID: UUID? = nil,
        reentrySourceNodeID: UUID? = nil,
        reentryTargetNodeID: UUID? = nil
    ) {
        self.finalNodeID = finalNodeID
        self.maximumRounds = maximumRounds
        self.entryNodeID = entryNodeID
        self.includesResult = includesResult
        self.exitNodeID = exitNodeID
        self.reentrySourceNodeID = reentrySourceNodeID
        self.reentryTargetNodeID = reentryTargetNodeID
    }

    private enum CodingKeys: String, CodingKey {
        case finalNodeID
        case maximumRounds
        case entryNodeID
        case includesResult
        case exitNodeID
        case reentrySourceNodeID
        case reentryTargetNodeID
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.finalNodeID = try values.decode(UUID.self, forKey: .finalNodeID)
        self.maximumRounds = try values.decode(Int.self, forKey: .maximumRounds)
        self.entryNodeID = try values.decodeIfPresent(UUID.self, forKey: .entryNodeID)
        self.includesResult = try values.decodeIfPresent(Bool.self, forKey: .includesResult) ?? true
        self.exitNodeID = try values.decodeIfPresent(UUID.self, forKey: .exitNodeID)
        self.reentrySourceNodeID = try values.decodeIfPresent(UUID.self, forKey: .reentrySourceNodeID)
        self.reentryTargetNodeID = try values.decodeIfPresent(UUID.self, forKey: .reentryTargetNodeID)
    }
}

/// A remembered creation destination; it is not an Agent binding.
public struct AgentWorkflowSessionReference: Codable, Equatable, Hashable, Sendable {
    public let serverID: String
    public let sessionID: UUID

    public init(_ identity: WorkspacePaneIdentity) {
        self.serverID = identity.serverID
        self.sessionID = identity.sessionID
    }
}

/// Provenance metadata copied when a built-in template is applied. The scheduler
/// does not dispatch on scenario IDs; this informs start hints, upgrades and discovery.
public struct AgentWorkflowTemplateSource: Codable, Equatable, Sendable {
    public let scenarioID: String
    public let version: Int
    public var taskHint: String?

    public init(scenarioID: String, version: Int, taskHint: String? = nil) {
        self.scenarioID = scenarioID
        self.version = version
        self.taskHint = taskHint
    }
}

/// Preconfigured runtime launch parameters for a workflow Role that spawns a
/// fresh or forked Agent tab on demand when first reached during a run.
public struct AgentWorkflowAgentLaunchSpec: Codable, Equatable, Sendable {
    public enum CreationMode: String, Codable, CaseIterable, Sendable {
        case fresh
        case fork

        public var title: String {
            switch self {
            case .fresh: "New session"
            case .fork: "Fork existing"
            }
        }
    }

    public enum ForkSource: Codable, Equatable, Hashable, Sendable {
        case role(UUID)
        case agent(AgentWorkflowTarget)
    }

    public enum Destination: String, Codable, CaseIterable, Sendable {
        case followBoundRole
        case existingRoom
        case newRoom

        public var title: String {
            switch self {
            case .followBoundRole: "Same folder as bound role"
            case .existingRoom: "Specific existing folder"
            case .newRoom: "New folder session"
            }
        }
    }

    public var pluginID: String
    public var providerID: String?
    public var modelSelection: AgentModelSelection?
    public var destination: Destination
    /// Target existing Room when `destination == .existingRoom`.
    public var session: AgentWorkflowSessionReference?
    /// Explicit working directory (required for `.newRoom` in fresh mode, optional override otherwise).
    public var workingDirectory: String?
    /// Optional custom room name when `destination == .newRoom` (defaults to workflow name).
    public var roomName: String?
    /// Optional target Host UUID when auto-creating a role inside a cross-Host Room workflow.
    /// When `nil`, provisions on the Coordinator Host.
    public var hostID: UUID?
    /// Creation strategy: absent or `.fresh` starts a new session; `.fork` forks an existing conversation.
    public var mode: CreationMode?
    /// Source conversation for `.fork` mode (either another workflow role or a live Agent target).
    public var forkSource: ForkSource?
    /// Model override policy for `.fork` mode (absent or `.inheritSource` inherits the source Agent's model).
    public var forkModelPolicy: AgentForkModelPolicy?
    /// When `true`, automatically closes this auto-created tab (without archiving) once the run finishes.
    public var autoRecycle: Bool?

    public var effectiveMode: CreationMode {
        mode ?? .fresh
    }

    public var shouldAutoRecycle: Bool {
        autoRecycle == true
    }

    public var usesEnhancementsFeature: Bool {
        effectiveMode == .fork || shouldAutoRecycle
    }

    public var inheritsForkSourceConfiguration: Bool {
        effectiveMode == .fork
            && providerID == nil
            && (forkModelPolicy == nil || forkModelPolicy == .inheritSource)
            && modelSelection == nil
    }

    public init(
        pluginID: String,
        providerID: String? = nil,
        modelSelection: AgentModelSelection? = nil,
        destination: Destination = .followBoundRole,
        session: AgentWorkflowSessionReference? = nil,
        workingDirectory: String? = nil,
        roomName: String? = nil,
        hostID: UUID? = nil,
        mode: CreationMode? = nil,
        forkSource: ForkSource? = nil,
        forkModelPolicy: AgentForkModelPolicy? = nil,
        autoRecycle: Bool? = nil
    ) {
        self.pluginID = pluginID
        self.providerID = providerID
        self.modelSelection = modelSelection
        self.destination = destination
        self.session = session
        self.workingDirectory = workingDirectory
        self.roomName = roomName
        self.hostID = hostID
        self.mode = mode
        self.forkSource = forkSource
        self.forkModelPolicy = forkModelPolicy
        self.autoRecycle = autoRecycle
    }

    public var summaryText: String {
        var parts: [String] = []
        if effectiveMode == .fork {
            parts.append("Fork")
        }
        parts.append(pluginID)
        if let providerID, !providerID.isEmpty {
            parts.append(providerID)
        }
        if let selection = modelSelection {
            parts.append(selection.model + (selection.effort.map { " (\($0))" } ?? ""))
        } else if effectiveMode == .fork, forkModelPolicy == .targetDefault {
            parts.append("Target default")
        }
        if shouldAutoRecycle {
            parts.append("Auto-close")
        }
        return parts.joined(separator: " · ")
    }

    public func validate(fallbackWorkingDirectory: String? = nil) throws {
        func checkBounded(_ value: String, maxBytes: Int, message: String) throws {
            guard
                !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                value.utf8.count <= maxBytes,
                !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw AgentWorkflowError(message)
            }
        }
        try checkBounded(pluginID, maxBytes: 64, message: "Choose a valid Agent plugin for auto-created roles.")
        if let providerID {
            try checkBounded(providerID, maxBytes: 128, message: "Use a valid provider identifier up to 128 bytes.")
        }
        if let selection = modelSelection {
            try checkBounded(selection.model, maxBytes: 256, message: "Use a nonempty model identifier up to 256 bytes.")
            if let effort = selection.effort {
                try checkBounded(effort, maxBytes: 256, message: "Use a nonempty effort identifier up to 256 bytes.")
            }
        }
        if let workingDirectory {
            try checkBounded(workingDirectory, maxBytes: 4_096, message: "Use a valid working folder up to 4096 bytes.")
        }
        if let roomName {
            try checkBounded(roomName, maxBytes: 128, message: "Use a valid folder label up to 128 bytes.")
        }
        switch effectiveMode {
        case .fresh:
            guard forkSource == nil else {
                throw AgentWorkflowError("Fork source can only be configured when auto-create mode is Fork.")
            }
            guard forkModelPolicy == nil else {
                throw AgentWorkflowError("Fork model policy can only be configured when auto-create mode is Fork.")
            }
        case .fork:
            guard forkSource != nil else {
                throw AgentWorkflowError("Choose a source role or live Agent when auto-create mode is Fork.")
            }
            switch forkModelPolicy {
            case .custom:
                guard modelSelection != nil else {
                    throw AgentWorkflowError("Choose a model when Fork model policy is Custom.")
                }
            case .inheritSource,
                 .targetDefault:
                guard modelSelection == nil else {
                    throw AgentWorkflowError("Clear the custom model selection when Fork model policy inherits the source or uses the target default.")
                }
            case nil:
                break
            }
        }
        switch destination {
        case .followBoundRole:
            break
        case .existingRoom:
            guard session != nil else {
                throw AgentWorkflowError("Choose an existing folder for this auto-created role.")
            }
        case .newRoom:
            if effectiveMode == .fresh {
                let effective = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines)
                let fallback = fallbackWorkingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard (effective?.isEmpty == false) || (fallback?.isEmpty == false) else {
                    throw AgentWorkflowError("Specify a working folder when starting in a new folder session for a role.")
                }
            }
        }
    }
}

/// A run keeps a value copy; later template edits never change an in-flight task.
public struct AgentWorkflowDefinition: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var revision: Int
    public var name: String
    public var hostID: UUID
    public var nodes: [AgentWorkflowNode]
    public var edges: [AgentWorkflowEdge]
    public var entryNodeID: UUID
    public var initialInput: AgentWorkflowInput
    public var loop: AgentWorkflowLoop?
    /// Launch preference only; it grants no execution or terminal access.
    public var creationSession: AgentWorkflowSessionReference?
    public var participants: [AgentWorkflowParticipant]?
    /// Participant IDs identify roles; agentTargets supplies their optional runtime binding.
    public var usesRoles: Bool?
    public var agentTargets: [UUID: AgentWorkflowTarget]?
    /// Optional runtime auto-creation launch specs per role (mutually exclusive with `agentTargets`).
    public var agentLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]?
    public var tags: [String]?
    /// Optional workflow-level target working directory used for directory consistency
    /// checks and as the default directory for auto-created roles.
    public var workingDirectory: String?
    /// Absent or false sends only the workflow's completion notification.
    public var notifyOnAgentCompletion: Bool?
    public var template: AgentWorkflowTemplateSource?
    /// Legacy v18 field decoded only for ledger migration (`run.definition.legacyRoomID` -> `run.roomID`)
    /// and never encoded on saved configurations (D1: configurations do not own a Room).
    package var legacyRoomID: UUID?
    /// `true` for code-generated built-in preset configurations (read-only, never persisted in ledger).
    public var isBuiltIn: Bool?

    public var isReadOnlyBuiltIn: Bool {
        isBuiltIn == true
    }

    public var hasCrossHostBindings: Bool {
        if let targets = agentTargets, targets.values.contains(where: { $0.hostID != hostID }) {
            return true
        }
        if let specs = agentLaunchSpecs, specs.values.contains(where: { ($0.hostID ?? hostID) != hostID }) {
            return true
        }
        return false
    }

    /// Returns a Room-agnostic copy with legacy `roomID` and remote-Host bindings/specs stripped,
    /// preserving workflow graph, steps, prompts, and local-Host bindings (D1 v18 -> v19 migration).
    public func strippingLegacyRoomOwnership() -> Self {
        var copy = self
        copy.legacyRoomID = nil
        if var targets = copy.agentTargets {
            targets = targets.filter { $0.value.hostID == hostID }
            copy.agentTargets = targets.isEmpty ? nil : targets
        }
        if var specs = copy.agentLaunchSpecs {
            specs = specs.filter { _, spec in
                guard (spec.hostID ?? hostID) == hostID else { return false }
                if spec.effectiveMode == .fork, case let .agent(sourceTarget) = spec.forkSource {
                    return sourceTarget.hostID == hostID
                }
                return true
            }
            copy.agentLaunchSpecs = specs.isEmpty ? nil : specs
        }
        return copy
    }

    public var usesEnhancementsFeature: Bool {
        agentLaunchSpecs?.values.contains(where: \.usesEnhancementsFeature) == true
    }

    public var usesAcceptanceFeature: Bool {
        loop?.reentrySourceNodeID != nil || loop?.reentryTargetNodeID != nil
    }

    public var builtInScenario: AgentWorkflowScenario? {
        guard isBuiltIn == true else { return nil }
        return AgentWorkflowScenario.builtIn(id: id) ?? template.flatMap { AgentWorkflowScenario(rawValue: $0.scenarioID) }
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case revision
        case name
        case hostID
        case nodes
        case edges
        case entryNodeID
        case initialInput
        case loop
        case creationSession
        case participants
        case usesRoles
        case agentTargets
        case agentLaunchSpecs
        case tags
        case workingDirectory
        case notifyOnAgentCompletion
        case template
        case roomID
        case isBuiltIn
        case legacyProjectID = "projectID"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.legacyProjectID) {
            let legacyValue = try container.decodeIfPresent(UUID.self, forKey: .legacyProjectID)
            if legacyValue != nil {
                throw DecodingError.dataCorruptedError(
                    forKey: .legacyProjectID,
                    in: container,
                    debugDescription: "Legacy projectID workflows are no longer supported; migrate to unified Room workflows (roomID)."
                )
            }
        }
        self.id = try container.decode(UUID.self, forKey: .id)
        self.revision = try container.decode(Int.self, forKey: .revision)
        self.name = try container.decode(String.self, forKey: .name)
        self.hostID = try container.decode(UUID.self, forKey: .hostID)
        self.nodes = try container.decode([AgentWorkflowNode].self, forKey: .nodes)
        self.edges = try container.decode([AgentWorkflowEdge].self, forKey: .edges)
        self.entryNodeID = try container.decode(UUID.self, forKey: .entryNodeID)
        self.initialInput = try container.decode(AgentWorkflowInput.self, forKey: .initialInput)
        self.loop = try container.decodeIfPresent(AgentWorkflowLoop.self, forKey: .loop)
        self.creationSession = try container.decodeIfPresent(AgentWorkflowSessionReference.self, forKey: .creationSession)
        self.participants = try container.decodeIfPresent([AgentWorkflowParticipant].self, forKey: .participants)
        self.usesRoles = try container.decodeIfPresent(Bool.self, forKey: .usesRoles)
        self.agentTargets = try container.decodeIfPresent([UUID: AgentWorkflowTarget].self, forKey: .agentTargets)
        self.agentLaunchSpecs = try container.decodeIfPresent([UUID: AgentWorkflowAgentLaunchSpec].self, forKey: .agentLaunchSpecs)
        self.tags = try container.decodeIfPresent([String].self, forKey: .tags)
        self.workingDirectory = try container.decodeIfPresent(String.self, forKey: .workingDirectory)
        self.notifyOnAgentCompletion = try container.decodeIfPresent(Bool.self, forKey: .notifyOnAgentCompletion)
        self.template = try container.decodeIfPresent(AgentWorkflowTemplateSource.self, forKey: .template)
        self.legacyRoomID = try container.decodeIfPresent(UUID.self, forKey: .roomID)
        self.isBuiltIn = try container.decodeIfPresent(Bool.self, forKey: .isBuiltIn)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(revision, forKey: .revision)
        try container.encode(name, forKey: .name)
        try container.encode(hostID, forKey: .hostID)
        try container.encode(nodes, forKey: .nodes)
        try container.encode(edges, forKey: .edges)
        try container.encode(entryNodeID, forKey: .entryNodeID)
        try container.encode(initialInput, forKey: .initialInput)
        try container.encodeIfPresent(loop, forKey: .loop)
        try container.encodeIfPresent(creationSession, forKey: .creationSession)
        try container.encodeIfPresent(participants, forKey: .participants)
        try container.encodeIfPresent(usesRoles, forKey: .usesRoles)
        try container.encodeIfPresent(agentTargets, forKey: .agentTargets)
        try container.encodeIfPresent(agentLaunchSpecs, forKey: .agentLaunchSpecs)
        try container.encodeIfPresent(tags, forKey: .tags)
        try container.encodeIfPresent(workingDirectory, forKey: .workingDirectory)
        try container.encodeIfPresent(notifyOnAgentCompletion, forKey: .notifyOnAgentCompletion)
        try container.encodeIfPresent(template, forKey: .template)
        try container.encodeIfPresent(isBuiltIn, forKey: .isBuiltIn)
    }

    public init(
        id: UUID = UUID(),
        revision: Int = 1,
        name: String,
        hostID: UUID,
        nodes: [AgentWorkflowNode],
        edges: [AgentWorkflowEdge],
        entryNodeID: UUID,
        initialInput: AgentWorkflowInput = .init(),
        loop: AgentWorkflowLoop? = nil,
        creationSession: AgentWorkflowSessionReference? = nil,
        participants: [AgentWorkflowParticipant]? = nil,
        workingDirectory: String? = nil,
        isBuiltIn: Bool? = nil
    ) {
        self.id = id
        self.revision = revision
        self.name = name
        self.hostID = hostID
        self.nodes = nodes
        self.edges = edges
        self.entryNodeID = entryNodeID
        self.initialInput = initialInput
        self.loop = loop
        self.creationSession = creationSession
        self.participants = participants
        self.workingDirectory = workingDirectory
        self.legacyRoomID = nil
        self.isBuiltIn = isBuiltIn
    }

    public var normalizedWorkingDirectoryInput: String? {
        guard let trimmed = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// Trims outer whitespace from `workingDirectory` and turns explicit blank strings into `nil`.
    /// `clearedByBlankValue` distinguishes an explicit blank string (clear intent) from an omitted
    /// `nil` field (which preserves an existing directory for older clients).
    public func normalizingWorkingDirectoryForSave() -> (definition: Self, clearedByBlankValue: Bool) {
        guard let raw = workingDirectory else {
            return (self, false)
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var copy = self
        if trimmed.isEmpty {
            copy.workingDirectory = nil
            return (copy, true)
        }
        copy.workingDirectory = trimmed
        return (copy, false)
    }

    /// Node order, rather than arrival order, determines a join's prompt order.
    public func upstream(of nodeID: UUID) -> [AgentWorkflowNode] {
        let sources = Set(edges.filter { $0.target == nodeID }.map(\.source))
        return nodes.filter { sources.contains($0.id) }
    }

    public var agentInstanceIDs: Set<UUID> {
        Set(nodes.compactMap(\.agentInstanceID))
    }

    public func instance(for agentID: UUID?, in instances: [AgentWorkflowInstance]) -> AgentWorkflowInstance? {
        guard let agentID else { return nil }
        if let target = agentTargets?[agentID] {
            return target.agentID.resolve(in: instances, identity: { $0.agentID }).value
        }
        guard usesRoles != true else { return nil }
        return instances.first { $0.id == agentID && $0.hostID == hostID }
    }

    public mutating func rememberTargets(from instances: [AgentWorkflowInstance]) {
        let ids = agentInstanceIDs.union(agents.map(\.id))
        var targets = (agentTargets ?? [:]).filter { ids.contains($0.key) }
        for id in ids where usesRoles != true && targets[id] == nil {
            targets[id] = instances.first { $0.id == id && $0.hostID == hostID }?.target
        }
        agentTargets = targets.isEmpty ? nil : targets
    }

    /// Retain participant IDs; only their durable destinations are extracted.
    public func resolvingAgents(in instances: [AgentWorkflowInstance]) -> Self {
        var resolved = self
        resolved.rememberTargets(from: instances)
        return resolved
    }

    public var agents: [AgentWorkflowParticipant] {
        if let participants {
            return participants
        }
        var seen: Set<UUID> = []
        return nodes.compactMap { node in
            guard let id = node.agentInstanceID, seen.insert(id).inserted else { return nil }
            return .init(agentInstanceID: id, name: node.name)
        }
    }

    public mutating func migrateToRoles(from instances: [AgentWorkflowInstance]) {
        guard usesRoles != true, !agents.isEmpty else { return }
        rememberTargets(from: instances)
        var roles = agents
        if
            roles.count == 2,
            let reviewer = nodes.first(where: { $0.kind == .agent && $0.name.caseInsensitiveCompare("Review") == .orderedSame })?.agentInstanceID,
            roles.contains(where: { $0.id == reviewer }) {
            for index in roles.indices {
                roles[index].name = roles[index].id == reviewer ? "Reviewer" : "Developer"
            }
        }
        participants = roles
        usesRoles = true
    }

    public mutating func bind(_ target: AgentWorkflowTarget?, to roleID: UUID) {
        guard agents.contains(where: { $0.id == roleID }) else { return }
        let previousTarget = agentTargets?[roleID]
        let hadLaunchSpec = agentLaunchSpecs?[roleID] != nil
        let shouldResetStepModels = if let target {
            (previousTarget != nil && previousTarget?.agentID != target.agentID) || hadLaunchSpec
        } else {
            previousTarget != nil || hadLaunchSpec
        }
        if shouldResetStepModels {
            for index in nodes.indices where nodes[index].agentInstanceID == roleID {
                nodes[index].modelSelection = nil
            }
        }
        agentTargets = agentTargets ?? [:]
        agentTargets?[roleID] = target
        if target != nil {
            agentLaunchSpecs?[roleID] = nil
            if agentLaunchSpecs?.isEmpty == true {
                agentLaunchSpecs = nil
            }
        }
    }

    public func launchSpec(for roleID: UUID?) -> AgentWorkflowAgentLaunchSpec? {
        guard let roleID, agentTargets?[roleID] == nil else { return nil }
        return agentLaunchSpecs?[roleID]
    }

    public mutating func setLaunchSpec(_ spec: AgentWorkflowAgentLaunchSpec?, for roleID: UUID) {
        guard let spec else {
            agentLaunchSpecs?[roleID] = nil
            if agentLaunchSpecs?.isEmpty == true {
                agentLaunchSpecs = nil
            }
            return
        }
        guard agents.contains(where: { $0.id == roleID }) else { return }
        let previousPlugin = agentLaunchSpecs?[roleID]?.pluginID
        if (previousPlugin != nil && previousPlugin != spec.pluginID) || agentTargets?[roleID] != nil {
            for index in nodes.indices where nodes[index].agentInstanceID == roleID {
                nodes[index].modelSelection = nil
            }
        }
        agentTargets?[roleID] = nil
        if agentTargets?.isEmpty == true {
            agentTargets = nil
        }
        agentLaunchSpecs = agentLaunchSpecs ?? [:]
        agentLaunchSpecs?[roleID] = spec
    }

    public func applyingRoleOverrides(
        bindings: [UUID: AgentWorkflowTarget]?,
        launchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]?,
        allowsCrossHost: Bool = false
    ) throws -> Self {
        let normalizedBindings = bindings?.isEmpty == true ? nil : bindings
        let normalizedSpecs = launchSpecs?.isEmpty == true ? nil : launchSpecs
        guard normalizedBindings != nil || normalizedSpecs != nil else { return self }
        if let normalizedBindings, let normalizedSpecs, !Set(normalizedBindings.keys).isDisjoint(with: Set(normalizedSpecs.keys)) {
            throw AgentWorkflowError("A workflow role cannot have both a live Agent binding and an auto-create launch configuration.")
        }
        let validRoleIDs = Set(agents.map(\.id))
        if let normalizedBindings {
            guard
                Set(normalizedBindings.keys).isSubset(of: validRoleIDs),
                allowsCrossHost || normalizedBindings.values.allSatisfy({ $0.hostID == hostID }) else {
                throw AgentWorkflowError("Choose Agents on this Host for the workflow's roles.")
            }
        }
        if let normalizedSpecs {
            guard Set(normalizedSpecs.keys).isSubset(of: validRoleIDs) else {
                throw AgentWorkflowError("Choose valid roles in this workflow for auto-created Agent overrides.")
            }
            for spec in normalizedSpecs.values {
                if !allowsCrossHost, let specHostID = spec.hostID, specHostID != hostID {
                    throw AgentWorkflowError("Auto-created Agents must run on this Host unless the workflow run belongs to a Room.")
                }
                try spec.validate(fallbackWorkingDirectory: workingDirectory)
            }
        }
        var copy = self
        // Apply launchSpecs first so roles moving off live Agents release their old
        // targets before other roles bind to those same targets in one swap.
        if let normalizedSpecs {
            for (role, spec) in normalizedSpecs {
                copy.setLaunchSpec(spec, for: role)
            }
        }
        if let normalizedBindings {
            for (role, target) in normalizedBindings {
                copy.bind(target, to: role)
            }
        }
        try copy.validate(allowsCrossHost: allowsCrossHost)
        return copy
    }

    public func applyingRoleBindings(
        _ bindings: [UUID: AgentWorkflowTarget]?,
        allowsCrossHost: Bool = false
    ) throws -> Self {
        try applyingRoleOverrides(bindings: bindings, launchSpecs: nil, allowsCrossHost: allowsCrossHost)
    }

    public func applyingRoleLaunchSpecs(
        _ overrides: [UUID: AgentWorkflowAgentLaunchSpec]?,
        allowsCrossHost: Bool = false
    ) throws -> Self {
        try applyingRoleOverrides(bindings: nil, launchSpecs: overrides, allowsCrossHost: allowsCrossHost)
    }

    /// Deterministic source used by a `.followBoundRole` auto-create role.
    public enum FollowDestinationSource: Equatable, Sendable {
        case boundInstance(AgentWorkflowInstance)
        case existingRoom(session: AgentWorkflowSessionReference, workingDirectory: String?)
        case explicitDirectory(String)
    }

    /// Resolves the deterministic room/directory source for a `.followBoundRole` role,
    /// inspecting only other active roles referenced by workflow nodes (`agentInstanceIDs`)
    /// in `agents` order.
    public func followDestinationSource(
        for roleID: UUID,
        in instances: [AgentWorkflowInstance],
        targetHostIDOverride: UUID? = nil
    ) -> FollowDestinationSource? {
        let usedRoleIDs = agentInstanceIDs
        let targetHostID = targetHostIDOverride ?? agentLaunchSpecs?[roleID]?.hostID ?? hostID
        let candidates = agents.filter { $0.id != roleID && usedRoleIDs.contains($0.id) }
        for candidate in candidates {
            if let bound = instance(for: candidate.id, in: instances), bound.hostID == targetHostID {
                return .boundInstance(bound)
            }
        }
        for candidate in candidates {
            guard let otherSpec = agentLaunchSpecs?[candidate.id] else { continue }
            guard (otherSpec.hostID ?? hostID) == targetHostID else { continue }
            let rawDir = otherSpec.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines)
            let nonEmptyDir = (rawDir?.isEmpty == false) ? rawDir : nil
            switch otherSpec.destination {
            case .existingRoom:
                if let session = otherSpec.session {
                    return .existingRoom(session: session, workingDirectory: nonEmptyDir)
                }
            case .newRoom:
                if let nonEmptyDir {
                    return .explicitDirectory(nonEmptyDir)
                }
            case .followBoundRole:
                if let nonEmptyDir {
                    return .explicitDirectory(nonEmptyDir)
                }
            }
        }
        return nil
    }

    /// Best-effort resolved working directory for a role from bound instances, launch
    /// specs, workflow target directory and optional session directories.
    public func resolvedWorkingDirectory(
        for roleID: UUID?,
        in instances: [AgentWorkflowInstance],
        sessionDirectories: [AgentWorkflowSessionReference: String] = [:]
    ) -> String? {
        var visited: Set<UUID> = []
        return resolvedWorkingDirectory(for: roleID, in: instances, sessionDirectories: sessionDirectories, visited: &visited)
    }

    private func resolvedWorkingDirectory(
        for roleID: UUID?,
        in instances: [AgentWorkflowInstance],
        sessionDirectories: [AgentWorkflowSessionReference: String],
        visited: inout Set<UUID>
    ) -> String? {
        guard let roleID, visited.insert(roleID).inserted else { return nil }
        if let bound = instance(for: roleID, in: instances) {
            return bound.workingDirectory
        }
        guard let spec = agentLaunchSpecs?[roleID] else { return nil }
        if let explicit = spec.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        if spec.effectiveMode == .fork {
            switch spec.destination {
            case .existingRoom:
                if let session = spec.session, let roomDir = sessionDirectories[session]?.trimmingCharacters(in: .whitespacesAndNewlines), !roomDir.isEmpty {
                    return roomDir
                }
                // R11: Never silently fall back to the Fork source directory when an existing
                // Room's live directory snapshot is unavailable.
                return nil
            case .followBoundRole,
                 .newRoom:
                if let sourceDir = resolvedForkSourceWorkingDirectory(for: spec, in: instances, sessionDirectories: sessionDirectories, visited: &visited) {
                    return sourceDir
                }
            }
        }
        if let target = normalizedWorkingDirectoryInput {
            return target
        }
        switch spec.destination {
        case .followBoundRole:
            switch followDestinationSource(for: roleID, in: instances) {
            case let .boundInstance(bound):
                return bound.workingDirectory
            case let .existingRoom(session, dir):
                if let dir = dir?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
                    return dir
                }
                if let roomDir = sessionDirectories[session]?.trimmingCharacters(in: .whitespacesAndNewlines), !roomDir.isEmpty {
                    return roomDir
                }
                return nil
            case let .explicitDirectory(dir):
                return dir
            case nil:
                return nil
            }
        case .existingRoom:
            if let session = spec.session, let roomDir = sessionDirectories[session]?.trimmingCharacters(in: .whitespacesAndNewlines), !roomDir.isEmpty {
                return roomDir
            }
            return nil
        case .newRoom:
            return nil
        }
    }

    public func resolvedForkSourceWorkingDirectory(
        for spec: AgentWorkflowAgentLaunchSpec,
        in instances: [AgentWorkflowInstance],
        sessionDirectories: [AgentWorkflowSessionReference: String] = [:]
    ) -> String? {
        var visited: Set<UUID> = []
        return resolvedForkSourceWorkingDirectory(for: spec, in: instances, sessionDirectories: sessionDirectories, visited: &visited)
    }

    private func resolvedForkSourceWorkingDirectory(
        for spec: AgentWorkflowAgentLaunchSpec,
        in instances: [AgentWorkflowInstance],
        sessionDirectories: [AgentWorkflowSessionReference: String],
        visited: inout Set<UUID>
    ) -> String? {
        guard spec.effectiveMode == .fork, let source = spec.forkSource else { return nil }
        switch source {
        case let .role(sourceRoleID):
            return resolvedWorkingDirectory(for: sourceRoleID, in: instances, sessionDirectories: sessionDirectories, visited: &visited)
        case let .agent(target):
            guard let matched = target.agentID.resolve(in: instances, identity: { $0.agentID }).value else { return nil }
            let trimmed = matched.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    public var usesSteps: Bool {
        participants != nil || nodes.contains { $0.initialTask != nil }
            || edges.contains { !$0.includesResult } || loop?.entryNodeID != nil || loop?.includesResult == false
            || agentInstanceIDs.count != nodes.filter { $0.kind == .agent }.count
    }

    public func initialTask(for node: AgentWorkflowNode) -> AgentWorkflowNode.InitialTask {
        node.initialTask ?? (node.id == entryNodeID ? .textAndAttachments : (node.kind == .agent ? .text : .omit))
    }

    public func initialTask(for node: AgentWorkflowNode, round: Int) -> AgentWorkflowNode.InitialTask {
        if round > 1, node.initialTaskScope == .firstRoundOnly {
            return .omit
        }
        return initialTask(for: node)
    }

    public func entryNodeID(round: Int) -> UUID {
        round > 1 ? (loop?.entryNodeID ?? entryNodeID) : entryNodeID
    }

    public func descendants(of id: UUID) -> Set<UUID> {
        var reached: Set<UUID> = [id]
        var previousCount = 0
        while reached.count != previousCount {
            previousCount = reached.count
            for edge in edges where reached.contains(edge.source) {
                reached.insert(edge.target)
            }
        }
        return reached
    }

    /// The exit is the sole connection from the repeated steps to the final phase.
    public var loopExit: AgentWorkflowEdge? {
        guard let target = loop?.exitNodeID else { return nil }
        return edges.first { $0.target == target }
    }

    public var loopReentrySourceNodeID: UUID? {
        loop?.reentrySourceNodeID
    }

    public var loopReentryTargetNodeID: UUID? {
        loop?.reentryTargetNodeID
    }

    public func isLoopReentrySource(_ nodeID: UUID) -> Bool {
        loop?.reentrySourceNodeID == nodeID
    }

    public var afterLoopNodeIDs: Set<UUID> {
        loop?.exitNodeID.map { descendants(of: $0) } ?? []
    }

    public func activeNodeIDs(round: Int) -> Set<UUID> {
        let reachable = round > 1 && loop != nil ? descendants(of: entryNodeID(round: round)) : Set(nodes.map(\.id))
        return reachable.subtracting(afterLoopNodeIDs)
    }

    public struct ContextSourcePlan: Equatable, Hashable, Sendable {
        public let nodeID: UUID
        public let round: Int
        public let includesResult: Bool

        public init(nodeID: UUID, round: Int, includesResult: Bool = true) {
            self.nodeID = nodeID
            self.round = round
            self.includesResult = includesResult
        }
    }

    /// Pre-loop Agent steps owned by the same role as `loopReentrySourceNodeID` (e.g. `Design test cases`).
    public var acceptanceDesignNodeIDs: [UUID] {
        guard
            let verifyID = loopReentrySourceNodeID,
            let verifyRoleID = nodes.first(where: { $0.id == verifyID })?.agentInstanceID,
            let loop else {
            return []
        }
        let afterLoop = afterLoopNodeIDs
        let loopEntry = loop.entryNodeID ?? entryNodeID
        let repeated = descendants(of: loopEntry).subtracting(afterLoop)
        return nodes.compactMap { node in
            guard
                node.kind == .agent,
                node.agentInstanceID == verifyRoleID,
                !afterLoop.contains(node.id),
                !repeated.contains(node.id) else {
                return nil
            }
            return node.id
        }
    }

    /// Pre-loop implementation Agent steps feeding the loop entry (preferring steps strictly
    /// downstream of `acceptanceDesignNodeIDs` so pre-design baseline steps are not duplicated).
    public var acceptanceImplementationNodeIDs: [UUID] {
        guard let verifyID = loopReentrySourceNodeID, let loop else { return [] }
        let verifyRoleID = nodes.first(where: { $0.id == verifyID })?.agentInstanceID
        let afterLoop = afterLoopNodeIDs
        let loopEntry = loop.entryNodeID ?? entryNodeID
        let repeated = descendants(of: loopEntry).subtracting(afterLoop)
        let preLoopUpstreams = upstream(of: loopEntry).filter { node in
            node.kind == .agent
                && node.agentInstanceID != verifyRoleID
                && !afterLoop.contains(node.id)
                && !repeated.contains(node.id)
        }
        let designIDs = acceptanceDesignNodeIDs
        if !designIDs.isEmpty {
            let afterDesign = preLoopUpstreams.filter { candidate in
                designIDs.contains { designID in
                    descendants(of: designID).contains(candidate.id)
                }
            }
            if !afterDesign.isEmpty {
                return afterDesign.map(\.id)
            }
        }
        return preLoopUpstreams.map(\.id)
    }

    /// Unified upstream source plan shared by runtime dispatch, pending delivery refreshes,
    /// and UI prompt previews (D2).
    public func expectedContextSources(
        for nodeID: UUID,
        round: Int,
        hasCompletedAcceptanceBeforeRound: Bool = false,
        lastAcceptanceReentryRound: Int? = nil,
        acceptanceReentryRounds: [Int] = [],
        currentRoundReenteredFromAcceptance: Bool = false
    ) -> [ContextSourcePlan] {
        if currentRoundReenteredFromAcceptance,
           nodeID == loopReentryTargetNodeID,
           let verifyID = loopReentrySourceNodeID {
            return [.init(nodeID: verifyID, round: round, includesResult: true)]
        }
        if nodeID == loopReentrySourceNodeID {
            var plans: [ContextSourcePlan] = []
            var seen: Set<String> = []
            func appendPlan(_ sourceNodeID: UUID, round sourceRound: Int, includesResult: Bool) {
                let key = "\(sourceRound):\(sourceNodeID.uuidString)"
                guard seen.insert(key).inserted else { return }
                plans.append(.init(nodeID: sourceNodeID, round: sourceRound, includesResult: includesResult))
            }
            for designID in acceptanceDesignNodeIDs {
                appendPlan(designID, round: 1, includesResult: true)
            }
            if round == 1 || !hasCompletedAcceptanceBeforeRound {
                for implID in acceptanceImplementationNodeIDs {
                    appendPlan(implID, round: 1, includesResult: true)
                }
            }
            if round > 1, let loop {
                var priorReentrySet = Set(acceptanceReentryRounds.filter { $0 > 0 && $0 < round })
                if let lastAcceptanceReentryRound, lastAcceptanceReentryRound > 0, lastAcceptanceReentryRound < round {
                    priorReentrySet.insert(lastAcceptanceReentryRound)
                }
                let sortedReentries = priorReentrySet.sorted()
                if let lastReentry = sortedReentries.last {
                    if let judgeID = loopReentryTargetNodeID {
                        for earlierRound in sortedReentries where earlierRound < lastReentry {
                            appendPlan(judgeID, round: earlierRound, includesResult: true)
                        }
                    }
                    appendPlan(nodeID, round: lastReentry, includesResult: true)
                    if let judgeID = loopReentryTargetNodeID {
                        appendPlan(judgeID, round: lastReentry, includesResult: true)
                    }
                    appendPlan(loop.finalNodeID, round: lastReentry, includesResult: true)
                }
                if let judgeID = loopReentryTargetNodeID {
                    appendPlan(judgeID, round: round - 1, includesResult: true)
                }
                appendPlan(loop.finalNodeID, round: round - 1, includesResult: true)
            }
            for upstreamNode in upstream(of: nodeID) {
                let includes = edges.contains { $0.source == upstreamNode.id && $0.target == nodeID && $0.includesResult }
                appendPlan(upstreamNode.id, round: round, includesResult: includes)
            }
            return plans
        }
        if nodeID == entryNodeID(round: round), round > 1, let loop {
            return [.init(nodeID: loop.finalNodeID, round: round - 1, includesResult: loop.includesResult)]
        }
        return upstream(of: nodeID).map { upstreamNode in
            let includes = edges.contains { $0.source == upstreamNode.id && $0.target == nodeID && $0.includesResult }
            return .init(nodeID: upstreamNode.id, round: round, includesResult: includes)
        }
    }

    public func includesContextSource(
        _ sourceNodeID: UUID,
        sourceRound: Int,
        for targetNodeID: UUID,
        targetRound: Int
    ) -> Bool {
        if targetNodeID == loopReentryTargetNodeID,
           sourceNodeID == loopReentrySourceNodeID,
           sourceRound == targetRound {
            return true
        }
        if targetNodeID == loopReentrySourceNodeID {
            if sourceRound == targetRound,
               edges.contains(where: { $0.source == sourceNodeID && $0.target == targetNodeID && $0.includesResult }) {
                return true
            }
            if sourceRound == 1,
               acceptanceDesignNodeIDs.contains(sourceNodeID) || acceptanceImplementationNodeIDs.contains(sourceNodeID) {
                return true
            }
            if sourceRound > 0, sourceRound < targetRound,
               sourceNodeID == loop?.finalNodeID
                || sourceNodeID == loopReentryTargetNodeID
                || sourceNodeID == loopReentrySourceNodeID {
                return true
            }
            return false
        }
        return sourceRound < targetRound
            ? loop?.includesResult == true
            : edges.contains { $0.source == sourceNodeID && $0.target == targetNodeID && $0.includesResult }
    }

    public func validate(allowsCrossHost: Bool = false) throws {
        let targets = (agentTargets ?? [:]).filter { id, _ in agents.contains { $0.id == id } }
        guard
            allowsCrossHost || targets.values.allSatisfy({ $0.hostID == hostID }),
            Set(targets.values.map(\.agentID)).count == targets.count else {
            throw AgentWorkflowError(
                allowsCrossHost
                    ? "Choose distinct Agent tabs across your Room."
                    : "Choose distinct Agent tabs on this Host."
            )
        }
        if let workingDirectory {
            guard
                !workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                workingDirectory.utf8.count <= 4_096,
                !workingDirectory.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw AgentWorkflowError("Use a valid workflow target working folder up to 4096 bytes.")
            }
        }
        if let launchSpecs = agentLaunchSpecs {
            let roleIDs = Set(agents.map(\.id))
            guard Set(launchSpecs.keys).isSubset(of: roleIDs) else {
                throw AgentWorkflowError("Auto-create settings must belong to defined roles in this workflow.")
            }
            for (roleID, spec) in launchSpecs {
                guard targets[roleID] == nil else {
                    throw AgentWorkflowError("A role cannot both bind an existing Agent and auto-create a new Agent.")
                }
                if !allowsCrossHost, let specHostID = spec.hostID, specHostID != hostID {
                    throw AgentWorkflowError("Auto-created Agents must run on this Host unless the workflow run belongs to a Room.")
                }
                try spec.validate(fallbackWorkingDirectory: workingDirectory)
            }
        }
        guard revision > 0, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentWorkflowError("A workflow needs a name and a positive revision.")
        }
        if let template {
            guard
                template.version > 0,
                !template.scenarioID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                template.scenarioID.utf8.count <= 64,
                !template.scenarioID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                template.taskHint.map({ $0.utf8.count <= 1_024 && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" }) }) ?? true else {
                throw AgentWorkflowError("Workflow template metadata needs a valid scenario ID, positive version and bounded hint.")
            }
        }
        let nodeIDs = Set(nodes.map(\.id))
        guard !nodes.isEmpty, nodeIDs.count == nodes.count, nodeIDs.contains(entryNodeID) else {
            throw AgentWorkflowError("Choose an entry and distinct workflow nodes.")
        }
        guard nodes.allSatisfy({ $0.kind == .agent ? $0.agentInstanceID != nil : $0.agentInstanceID == nil && !$0.allowsFinish && $0.completion == .replyEnded }) else {
            throw AgentWorkflowError("Agent steps need a role. Content and approval steps cannot bind a role or request completion.")
        }
        guard
            Set(agents.map(\.id)).count == agents.count,
            agents.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
            agentInstanceIDs.isSubset(of: Set(agents.map(\.id))) else {
            throw AgentWorkflowError("Choose distinct roles and assign each Agent step to a role.")
        }
        guard nodes.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw AgentWorkflowError("Each step needs a name.")
        }
        for node in nodes {
            if let selection = node.modelSelection {
                let values = [selection.model] + (selection.effort.map { [$0] } ?? [])
                guard
                    node.kind == .agent, values.allSatisfy({
                        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 256
                            && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                    }) else { throw AgentWorkflowError("Only Agent steps can select a model and effort, with nonempty identifiers up to 256 bytes.") }
            }
        }
        guard
            Set(edges.map { AgentWorkflowEdge(source: $0.source, target: $0.target) }).count == edges.count,
            edges.allSatisfy({ nodeIDs.contains($0.source) && nodeIDs.contains($0.target) && $0.source != $0.target }) else {
            throw AgentWorkflowError("Connections must join distinct, existing nodes without duplicates.")
        }
        guard upstream(of: entryNodeID).isEmpty else {
            throw AgentWorkflowError("The entry cannot have an upstream connection. Configure loops separately.")
        }

        var visited: Set<UUID> = []
        var remaining = nodes.map(\.id)
        while !remaining.isEmpty {
            let ready = remaining.filter { nodeID in
                upstream(of: nodeID).allSatisfy { visited.contains($0.id) }
            }
            guard !ready.isEmpty else { throw AgentWorkflowError("Connections inside a round cannot form a cycle.") }
            for nodeID in ready {
                guard nodeID == entryNodeID || !upstream(of: nodeID).isEmpty else {
                    throw AgentWorkflowError("Every node must be reachable from the entry.")
                }
                visited.insert(nodeID)
            }
            remaining.removeAll { visited.contains($0) }
        }

        try validateApprovals()
        try validateForkRoleDependencies(allowsCrossHost: allowsCrossHost)
        let afterLoop = afterLoopNodeIDs
        for id in agentInstanceIDs {
            let steps = nodes.filter { $0.agentInstanceID == id }
            for (index, step) in steps.enumerated() {
                for other in steps.dropFirst(index + 1) {
                    // The exit phase starts after the repeating phase is done.
                    if afterLoop.contains(step.id) != afterLoop.contains(other.id) {
                        continue
                    }
                    guard descendants(of: step.id).contains(other.id) || descendants(of: other.id).contains(step.id) else {
                        throw AgentWorkflowError("Steps using the same Agent must be connected in sequence, so their terminal inputs cannot overlap.")
                    }
                }
            }
        }

        if let loop {
            let body = nodeIDs.subtracting(afterLoop)
            let bodyEdges = edges.filter { body.contains($0.target) }
            let exits = body.subtracting(bodyEdges.map(\.source))
            let loopEntry = loop.entryNodeID ?? entryNodeID
            guard loop.maximumRounds > 0, body.contains(loopEntry), body.contains(entryNodeID), exits == [loop.finalNodeID] else {
                throw AgentWorkflowError("A loop needs a positive round limit and one final node reached by every branch.")
            }
            let repeated = descendants(of: loopEntry).subtracting(afterLoop)
            guard bodyEdges.allSatisfy({ !repeated.contains($0.target) || repeated.contains($0.source) || $0.target == loopEntry }) else {
                throw AgentWorkflowError("Repeated steps can depend on first-round steps only at the loop entry.")
            }
            if loop.exitNodeID != nil {
                guard
                    let exit = loopExit, nodeIDs.contains(exit.target), repeated.contains(exit.source), exit.includesResult,
                    nodes.contains(where: { $0.id == exit.source && $0.kind == .agent }),
                    edges.filter({ body.contains($0.source) && afterLoop.contains($0.target) }) == [exit] else {
                    throw AgentWorkflowError("The after-loop steps need a single connection carrying output from an Agent inside the loop.")
                }
                let following = descendants(of: exit.source)
                guard body.allSatisfy({ following.contains($0) || descendants(of: $0).contains(exit.source) }) else {
                    throw AgentWorkflowError("The loop exit step must run before or after every other step in the repeating phase.")
                }
            }
            if loop.reentrySourceNodeID != nil || loop.reentryTargetNodeID != nil {
                guard
                    let exit = loopExit,
                    let reentrySourceID = loop.reentrySourceNodeID,
                    let reentryTargetID = loop.reentryTargetNodeID,
                    reentrySourceID == loop.exitNodeID,
                    let sourceNode = nodes.first(where: { $0.id == reentrySourceID }),
                    sourceNode.kind == .agent,
                    sourceNode.completion == .explicit,
                    !sourceNode.allowsFinish,
                    !requiresApproval(reentrySourceID),
                    let targetNode = nodes.first(where: { $0.id == reentryTargetID }),
                    targetNode.kind == .agent,
                    !requiresApproval(reentryTargetID),
                    repeated.contains(reentryTargetID),
                    reentryTargetID != exit.source else {
                    throw AgentWorkflowError("Loop reentry must pair the explicit after-loop verification Agent step with the unique immediate downstream Agent step inside the repeating phase.")
                }
                let followingBody = descendants(of: exit.source).intersection(body).subtracting([exit.source])
                let immediateReentryTargets = followingBody.filter { candidateID in
                    upstream(of: candidateID).allSatisfy { !followingBody.contains($0.id) }
                }
                guard immediateReentryTargets == [reentryTargetID] else {
                    throw AgentWorkflowError("Loop reentry must target the unique immediate downstream Agent step after the loop exit step.")
                }
            }
        }
    }

    private func provisioningTriggerNodes(for roleID: UUID) -> (direct: Set<UUID>, artifactPublisher: Set<UUID>) {
        var direct: Set<UUID> = []
        var artifactPublisher: Set<UUID> = []
        for node in nodes {
            if node.kind == .agent, node.agentInstanceID == roleID {
                direct.insert(node.id)
            } else if node.kind == .approval, approvalAction(for: node.id)?.agentInstanceID == roleID {
                direct.insert(node.id)
            }
            let producerID = node.kind == .approval ? approvalAction(for: node.id)?.id : node.id
            if
                let producerID,
                let gate = approvalRequiringArtifacts(fedBy: producerID),
                approvalAction(for: gate.id)?.agentInstanceID == roleID {
                artifactPublisher.insert(node.id)
            }
        }
        return (direct, artifactPublisher)
    }

    private func validateForkRoleDependencies(allowsCrossHost: Bool) throws {
        guard let launchSpecs = agentLaunchSpecs, !launchSpecs.isEmpty else { return }
        let roleIDs = Set(agents.map(\.id))
        var outgoing: [UUID: [UUID]] = [:]
        for edge in edges {
            outgoing[edge.source, default: []].append(edge.target)
        }
        for (roleID, spec) in launchSpecs where spec.effectiveMode == .fork {
            let targetHostID = spec.hostID ?? hostID
            switch spec.forkSource {
            case let .agent(target):
                if target.hostID != targetHostID {
                    throw AgentWorkflowError("A forked role must run on the same Host as its source Agent.")
                }
            case let .role(sourceRoleID):
                guard sourceRoleID != roleID else {
                    throw AgentWorkflowError("A role cannot fork from itself.")
                }
                guard roleIDs.contains(sourceRoleID) else {
                    throw AgentWorkflowError("Choose a valid source role in this workflow when auto-creating via Fork.")
                }
                // Cycle check across chained fork specs.
                var visited: Set<UUID> = [roleID]
                var cursor: UUID? = sourceRoleID
                while let current = cursor {
                    guard visited.insert(current).inserted else {
                        throw AgentWorkflowError("Fork role dependencies cannot form a cycle.")
                    }
                    if let nextSpec = launchSpecs[current], nextSpec.effectiveMode == .fork, case let .role(nextRole) = nextSpec.forkSource {
                        cursor = nextRole
                    } else {
                        cursor = nil
                    }
                }
                // Same-Host check against resolved source host when known (including
                // local auto-create specs whose `hostID` is omitted / defaults to `hostID`).
                let resolvedSourceHostID: UUID? = if let sourceSpec = launchSpecs[sourceRoleID] {
                    sourceSpec.hostID ?? hostID
                } else if let sourceTarget = agentTargets?[sourceRoleID] {
                    sourceTarget.hostID
                } else {
                    nil
                }
                if let resolvedSourceHostID, resolvedSourceHostID != targetHostID {
                    throw AgentWorkflowError("A forked role must run on the same Host as its source role.")
                } else if resolvedSourceHostID == nil, targetHostID != hostID, !allowsCrossHost {
                    throw AgentWorkflowError("A forked role must run on this Host unless the workflow run belongs to a Room.")
                }
                // Same-plugin check when source role is also auto-create.
                if let sourceSpec = launchSpecs[sourceRoleID], sourceSpec.pluginID != spec.pluginID {
                    throw AgentWorkflowError("A forked role must use the same Agent engine as its source role (\(sourceSpec.pluginID)).")
                }
                // When the source role is also lazily auto-created, verify via DAG dominance that
                // an agent step of `sourceRoleID` executes strictly before ANY provisioning trigger
                // of `roleID` (including artifact-approval publisher pre-provisioning).
                if launchSpecs[sourceRoleID] != nil {
                    let sourceExecuted = Set(nodes.filter { $0.kind == .agent && $0.agentInstanceID == sourceRoleID }.map(\.id))
                    let destTriggers = provisioningTriggerNodes(for: roleID)
                    let destAll = destTriggers.direct.union(destTriggers.artifactPublisher)
                    guard !destAll.isEmpty else { continue }
                    guard !sourceExecuted.isEmpty else {
                        throw AgentWorkflowError("A role that forks from another auto-created role requires its source role to run earlier in the workflow.")
                    }
                    var seen: Set<UUID> = []
                    var queue: [UUID] = [entryNodeID]
                    while !queue.isEmpty {
                        let current = queue.removeFirst()
                        guard seen.insert(current).inserted else { continue }
                        if destAll.contains(current) {
                            throw AgentWorkflowError("A role that forks from another auto-created role must run strictly after its source role (not before or in parallel).")
                        }
                        if sourceExecuted.contains(current) {
                            continue
                        }
                        queue.append(contentsOf: outgoing[current] ?? [])
                    }
                }
            case nil:
                throw AgentWorkflowError("Choose a source role or live Agent when auto-create mode is Fork.")
            }
        }
    }
}

public struct AgentWorkflowError: LocalizedError, Equatable, Sendable {
    public let message: String
    public var errorDescription: String? {
        message
    }

    public init(_ message: String) {
        self.message = message
    }
}
