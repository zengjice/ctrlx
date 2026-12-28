import Foundation

/// Captured when the menu opens; the Host must still match this identity before launch.
public struct AgentForkSource: Codable, Sendable, Equatable, Identifiable {
    public let paneID: String
    public let sessionID: String
    public let pluginID: String
    public let sessionName: String
    public let windowID: String
    public let workingDirectory: String
    public let workspaceIdentity: WorkspacePaneIdentity?
    public static let handoffSupportedPluginIDs: Set = ["codex", "claude-code", "antigravity"]

    public var supportsFork: Bool {
        true
    }

    public var supportsHandoff: Bool {
        Self.handoffSupportedPluginIDs.contains(pluginID)
    }

    public func supportsForkOrHandoff(hostSupportsHandoff: Bool) -> Bool {
        supportsFork || (hostSupportsHandoff && supportsHandoff)
    }

    public static func isValidSessionID(_ id: String, pluginID: String) -> Bool {
        if pluginID == "opencode" {
            return id.wholeMatch(of: /ses_[A-Za-z0-9]{1,128}/) != nil
        }
        return UUID(uuidString: id) != nil
    }

    public var id: String {
        paneID
    }

    public static func unavailableReason(panes: [PaneState]) -> String? {
        unavailableReason(panes: panes, hostSupportsHandoff: false)
    }

    public static func unavailableReason(panes: [PaneState], hostSupportsHandoff: Bool) -> String? {
        if panes.contains(where: { AgentForkSource(pane: $0)?.supportsForkOrHandoff(hostSupportsHandoff: hostSupportsHandoff) == true }) {
            return nil
        }
        let supported = panes.filter { ["codex", "claude-code", "traex", "pi", "opencode", "antigravity"].contains($0.agentSession?.pluginID ?? "") }
        guard !supported.isEmpty else {
            return "Fork requires a recognized Agent with native session support."
        }
        if supported.allSatisfy({ pane in !isValidSessionID(pane.claudeSessionID ?? "", pluginID: pane.agentSession?.pluginID ?? "") }) {
            return "The conversation ID is not verified yet. Wait for Agent activity to restore it."
        }
        return "The source Agent's working directory is unavailable."
    }

    public init?(pane: PaneState) {
        guard
            let agent = pane.agentSession,
            ["codex", "claude-code", "traex", "pi", "antigravity", "opencode"].contains(agent.pluginID),
            let sessionID = pane.claudeSessionID, Self.isValidSessionID(sessionID, pluginID: agent.pluginID),
            let directory = pane.currentPath, directory.hasPrefix("/"),
            !directory.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        self.paneID = pane.paneId
        self.sessionID = sessionID
        self.pluginID = agent.pluginID
        self.sessionName = pane.sessionName
        self.windowID = pane.stableWindowId
        self.workingDirectory = directory
        self.workspaceIdentity = pane.workspaceIdentity
    }

    /// Legacy peers omit workspace identity. The Host captures its current
    /// identity after this initial match, before any asynchronous preparation.
    public func matches(_ current: Self) -> Bool {
        paneID == current.paneID && sessionID == current.sessionID && pluginID == current.pluginID
            && sessionName == current.sessionName && windowID == current.windowID
            && workingDirectory == current.workingDirectory
            && (workspaceIdentity == nil || workspaceIdentity == current.workspaceIdentity)
    }
}

public struct AgentForkWorktree: Codable, Sendable, Equatable {
    public let repositoryRoot: String
    public let primaryRoot: String
    public let head: String
    public let relativeDirectory: String
    public let hasUncommittedChanges: Bool

    public init(repositoryRoot: String, primaryRoot: String, head: String, relativeDirectory: String, hasUncommittedChanges: Bool) {
        self.repositoryRoot = repositoryRoot
        self.primaryRoot = primaryRoot
        self.head = head
        self.relativeDirectory = relativeDirectory
        self.hasUncommittedChanges = hasUncommittedChanges
    }

    public func directory(name: String) -> String {
        (primaryRoot as NSString).appendingPathComponent(".worktrees/\(name)")
    }

    public static func isValidName(_ name: String) -> Bool {
        name.utf8.count <= 80 && name != "HEAD" && !name.contains("..") && !name.hasSuffix(".") && !name.hasSuffix(".lock")
            && name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil
    }

    public func request(name: String, allowUncommittedChanges: Bool) throws -> ForkAgentSession.Worktree {
        guard Self.isValidName(name) else { throw AgentForkError("Choose a valid worktree name.") }
        guard !hasUncommittedChanges || allowUncommittedChanges else {
            throw AgentForkError("Confirm that uncommitted and untracked files will not be copied.")
        }
        return .init(name: name, expectedHead: head, allowUncommittedChanges: allowUncommittedChanges)
    }
}

public enum AgentForkModelPolicy: String, Codable, Sendable, Equatable {
    /// Inherit the source session's verified model and reasoning effort
    /// (live model first, then confirmable startup model).
    case inheritSource = "inherit_source"
    /// Use the target account/Provider's own default model and reasoning effort.
    case targetDefault = "target_default"
    /// Use the caller's explicit `modelSelection`.
    case custom
}

public struct AgentForkPreparation: Codable, Sendable, Equatable {
    public struct SourceSettings: Codable, Sendable, Equatable {
        public enum ModelSource: String, Codable, Sendable, Equatable {
            case live
            case startup
        }

        public let providerID: String?
        public let modelSelection: AgentModelSelection?
        /// Native catalog name for display; the selection retains its canonical ID.
        public let modelName: String?
        /// Indicates whether `modelSelection` came from live runtime reporting or
        /// confirmable startup arguments. Older Hosts omit this field.
        public let modelSource: ModelSource?
        /// Native model catalog observed from the source session for Fork model
        /// customization. Older Hosts omit this field.
        public let modelOptions: [AgentModelOption]?

        public init(
            providerID: String?,
            modelSelection: AgentModelSelection?,
            modelName: String? = nil,
            modelSource: ModelSource? = nil,
            modelOptions: [AgentModelOption]? = nil
        ) {
            self.providerID = providerID
            self.modelSelection = modelSelection
            self.modelName = modelName
            self.modelSource = modelSource
            self.modelOptions = modelOptions
        }
    }

    public let source: AgentForkSource
    public let worktree: AgentForkWorktree?
    public let worktreeUnavailableReason: String?
    public let providers: [AgentProviderOption]?
    /// Older Hosts omit this field and only support inheritance for Quick Fork.
    public let sourceSettings: SourceSettings?
    /// Older Hosts omit cross-Agent handoff fields; clients stay on native Fork.
    public let handoffTargets: [AgentHandoffTargetOption]?
    public let handoffPreview: AgentHandoffPreview?
    public let handoffUnavailableReason: String?
    public let handoffReturnTargets: [AgentHandoffReturnTarget]?
    /// Optional per-Provider static model catalogs (e.g. configured custom API Providers)
    /// collected without invoking CtrlXVault or Touch ID. Older Hosts omit this field.
    public let providerModelOptions: [String: [AgentModelOption]]?

    public init(
        source: AgentForkSource,
        worktree: AgentForkWorktree?,
        worktreeUnavailableReason: String? = nil,
        providers: [AgentProviderOption]? = nil,
        sourceSettings: SourceSettings? = nil,
        handoffTargets: [AgentHandoffTargetOption]? = nil,
        handoffPreview: AgentHandoffPreview? = nil,
        handoffUnavailableReason: String? = nil,
        handoffReturnTargets: [AgentHandoffReturnTarget]? = nil,
        providerModelOptions: [String: [AgentModelOption]]? = nil
    ) {
        self.source = source
        self.worktree = worktree
        self.worktreeUnavailableReason = worktreeUnavailableReason
        self.providers = providers
        self.sourceSettings = sourceSettings
        self.handoffTargets = handoffTargets
        self.handoffPreview = handoffPreview
        self.handoffUnavailableReason = handoffUnavailableReason
        self.handoffReturnTargets = handoffReturnTargets
        self.providerModelOptions = providerModelOptions
    }
}

public struct PrepareAgentFork: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage
    /// Large native transcripts require a complete streamed integrity check.
    public static let commandTimeout: TimeInterval = 180
    public let source: AgentForkSource
    /// When `false`, the Host returns lightweight cross-Agent target options
    /// without exporting and parsing the full native transcript for preview.
    /// `nil` (older Viewers and CLI) defaults to `true` for full compatibility.
    public let includeHandoffPreview: Bool?
    /// When `false`, the Host returns immediately without blocking on cold model
    /// catalog discovery (warming in background so a subsequent `true` request
    /// joins the single-flight warm-up). `nil` (older Viewers and CLI) defaults
    /// to `true` for full compatibility.
    public let awaitModelCatalog: Bool?

    public init(
        source: AgentForkSource,
        includeHandoffPreview: Bool? = nil,
        awaitModelCatalog: Bool? = nil
    ) {
        self.source = source
        self.includeHandoffPreview = includeHandoffPreview
        self.awaitModelCatalog = awaitModelCatalog
    }

    public var commandType: CommandType {
        .prepareAgentFork(self)
    }
}

public struct ForkAgentSession: CommandSpec, Equatable {
    public static let commandTimeout: TimeInterval = 180
    public typealias Response = CommandResponseMessage
    public struct Worktree: Codable, Sendable, Equatable {
        public let name: String
        public let expectedHead: String
        public let allowUncommittedChanges: Bool
        public init(name: String, expectedHead: String, allowUncommittedChanges: Bool = false) {
            self.name = name
            self.expectedHead = expectedHead
            self.allowUncommittedChanges = allowUncommittedChanges
        }
    }

    /// Kept across a transport retry so a delayed reply cannot create a second fork.
    public let requestID: UUID
    public let source: AgentForkSource
    /// Optional so requests from clients without the naming panel still decode.
    public let windowName: String?
    public let worktree: Worktree?
    /// A different existing directory on the Host. `nil` keeps the source
    /// directory, or the new worktree when `worktree` is present.
    public let workingDirectory: String?
    /// Optional target Provider. `nil` uses the current CLI configuration.
    public let targetProviderID: String?
    /// Keep the verified source Provider and invocation instead of launch defaults.
    public let inheritsSourceConfiguration: Bool?
    /// Target Agent plugin ID for cross-Agent handoff or portable same-Agent context fork.
    /// `nil` (or equal to `source.pluginID` without `useContextFork`) runs native Fork.
    public let targetPluginID: String?
    /// Explicitly use portable context delivery for a same-type Agent.
    /// Older Hosts ignore this field; Viewers must gate it by Host capability.
    public let useContextFork: Bool?
    /// Continuation instruction appended to the rendered handoff context.
    public let continuationPrompt: String?
    /// Historical item IDs explicitly pinned by the user into the handoff budget.
    public let pinnedItemIDs: [String]?
    public let returnToHandoffID: UUID?
    /// Native Fork model policy (inherit source, target account default, or custom).
    /// Older Hosts ignore this field; Viewers gate it behind `supportsAgentForkModelCustomization`.
    public let modelPolicy: AgentForkModelPolicy?
    /// Explicit model + optional reasoning effort used when `modelPolicy == .custom`.
    public let modelSelection: AgentModelSelection?
    /// Reasoning effort override combined with the inherited source model when
    /// `modelPolicy == .inheritSource` (e.g. CLI `--effort high` without `--model`).
    public let customEffort: String?

    public var usesForkModelCustomization: Bool {
        modelPolicy != nil || modelSelection != nil || customEffort != nil
    }

    public var isCrossAgentHandoff: Bool {
        guard let targetPluginID else { return false }
        return useContextFork == true || returnToHandoffID != nil || targetPluginID != source.pluginID || !source.supportsFork
    }

    public init(
        requestID: UUID = UUID(),
        source: AgentForkSource,
        windowName: String? = nil,
        worktree: Worktree? = nil,
        workingDirectory: String? = nil,
        targetProviderID: String? = nil,
        inheritsSourceConfiguration: Bool? = nil,
        targetPluginID: String? = nil,
        useContextFork: Bool? = nil,
        continuationPrompt: String? = nil,
        pinnedItemIDs: [String]? = nil,
        returnToHandoffID: UUID? = nil,
        modelPolicy: AgentForkModelPolicy? = nil,
        modelSelection: AgentModelSelection? = nil,
        customEffort: String? = nil
    ) {
        self.requestID = requestID
        self.source = source
        self.windowName = windowName
        self.worktree = worktree
        self.workingDirectory = workingDirectory
        self.targetProviderID = targetProviderID
        self.inheritsSourceConfiguration = inheritsSourceConfiguration
        self.targetPluginID = targetPluginID
        self.useContextFork = useContextFork
        self.continuationPrompt = continuationPrompt
        self.pinnedItemIDs = pinnedItemIDs
        self.returnToHandoffID = returnToHandoffID
        self.modelPolicy = modelPolicy
        self.modelSelection = modelSelection
        self.customEffort = customEffort
    }

    private static func isValidModelToken(_ value: String, maxBytes: Int) -> Bool {
        !value.isEmpty
            && !value.hasPrefix("-")
            && value.utf8.count <= maxBytes
            && !value.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }
    }

    public func validateName() throws {
        if useContextFork == true {
            guard source.supportsHandoff, targetPluginID == source.pluginID, returnToHandoffID == nil else {
                throw AgentForkError("Context Fork requires a supported same-type Agent and a new conversation.")
            }
        }
        if returnToHandoffID != nil {
            guard
                targetPluginID != nil, windowName == nil, worktree == nil, workingDirectory == nil,
                targetProviderID == nil, inheritsSourceConfiguration != true, !usesForkModelCustomization else {
                throw AgentForkError("Continuing a previous Agent keeps its tab, directory and configuration.")
            }
        }
        if isCrossAgentHandoff {
            if inheritsSourceConfiguration == true {
                throw AgentForkError("Cross-Agent handoff cannot inherit the source Agent's runtime configuration.")
            }
            if usesForkModelCustomization {
                throw AgentForkError("Custom Fork model and reasoning effort options are only supported for native Fork.")
            }
            guard let targetPluginID, AgentForkSource.handoffSupportedPluginIDs.contains(targetPluginID) else {
                throw AgentForkError("Choose a supported target Agent for context handoff.")
            }
            if let continuationPrompt {
                guard
                    continuationPrompt.utf8.count <= 16_384,
                    continuationPrompt.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t" })
                else {
                    throw AgentForkError("The continuation instruction is too long or contains unsupported control characters.")
                }
            }
            if let pinnedItemIDs {
                guard
                    pinnedItemIDs.count <= 256,
                    pinnedItemIDs.allSatisfy({
                        !$0.isEmpty && $0.utf8.count <= 256 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                    })
                else {
                    throw AgentForkError("Pinned context item IDs are invalid.")
                }
            }
        } else {
            if continuationPrompt != nil || pinnedItemIDs != nil {
                throw AgentForkError("Continuation instructions and pinned context items require cross-Agent handoff.")
            }
            if inheritsSourceConfiguration == true, targetProviderID != nil {
                throw AgentForkError("An inherited Fork must keep its source Provider.")
            }
            if inheritsSourceConfiguration == true {
                if modelPolicy == .targetDefault || modelPolicy == .custom || modelSelection != nil || customEffort != nil {
                    throw AgentForkError("An inherited Fork cannot override model policy or custom model settings.")
                }
            }
            if let modelSelection {
                guard Self.isValidModelToken(modelSelection.model, maxBytes: 199) else {
                    throw AgentForkError("Choose a valid custom model ID without spaces or control characters.")
                }
                if let effort = modelSelection.effort {
                    guard Self.isValidModelToken(effort, maxBytes: 64) else {
                        throw AgentForkError("Choose a valid reasoning effort without spaces or control characters.")
                    }
                }
            }
            if let customEffort {
                guard Self.isValidModelToken(customEffort, maxBytes: 64) else {
                    throw AgentForkError("Choose a valid reasoning effort without spaces or control characters.")
                }
                guard modelSelection == nil else {
                    throw AgentForkError("Specify reasoning effort inside the custom model selection instead of customEffort.")
                }
            }
            switch modelPolicy {
            case .custom:
                guard modelSelection != nil, customEffort == nil else {
                    throw AgentForkError("Custom Fork model policy requires a custom model ID.")
                }
            case .targetDefault:
                guard modelSelection == nil, customEffort == nil else {
                    throw AgentForkError("Target default model policy cannot be combined with custom model or reasoning effort overrides.")
                }
            case .inheritSource:
                guard modelSelection == nil else {
                    throw AgentForkError("Inherit source model policy cannot be combined with a custom model selection.")
                }
            case nil:
                guard modelSelection == nil else {
                    throw AgentForkError("Custom model selection requires modelPolicy = custom.")
                }
            }
        }
        if let windowName {
            guard
                !windowName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                !windowName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { throw AgentForkError("Enter a window name without line breaks or control characters.") }
        }
        if let worktree {
            guard AgentForkWorktree.isValidName(worktree.name) else {
                throw AgentForkError("Use a worktree name starting with a letter or number, followed by letters, numbers, ., _ or -. Do not use HEAD, .., or end with . or .lock.")
            }
            guard windowName == nil || windowName == worktree.name else {
                throw AgentForkError("The window, branch and worktree directory must use the same name.")
            }
        }
        if let workingDirectory {
            guard worktree == nil else {
                throw AgentForkError("Choose either a Host directory or a new worktree, not both.")
            }
            guard
                !workingDirectory.isEmpty,
                !workingDirectory.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                workingDirectory.hasPrefix("/") || workingDirectory == "~" || workingDirectory.hasPrefix("~/")
            else {
                throw AgentForkError("Enter an absolute Host directory or ~/… without control characters.")
            }
        }
    }

    public var commandType: CommandType {
        .forkAgentSession(self)
    }
}

public struct AgentForkError: Error, LocalizedError, Sendable {
    public enum Reason: Equatable, Sendable { case historyMissing }
    public let message: String
    public let reason: Reason?
    public init(_ message: String, reason: Reason? = nil) {
        self.message = message
        self.reason = reason
    }

    public var errorDescription: String? {
        message
    }
}
