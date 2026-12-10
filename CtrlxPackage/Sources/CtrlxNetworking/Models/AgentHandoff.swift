import Foundation

/// A previous conversation in this verified handoff chain, not an arbitrary pane.
public struct AgentHandoffReturnTarget: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let source: AgentForkSource
    public let unavailableReason: String?

    public init(id: UUID, source: AgentForkSource, unavailableReason: String? = nil) {
        self.id = id
        self.source = source
        self.unavailableReason = unavailableReason
    }
}

/// Selectable target Agent engine presented inside the unified Fork / Hand Off panel.
public struct AgentHandoffTargetOption: Codable, Sendable, Equatable, Identifiable {
    public let pluginID: String
    public let displayName: String
    public let isNativeFork: Bool
    public let providers: [AgentProviderOption]
    public let defaultProviderID: String?
    public let unavailableReason: String?

    public var id: String {
        pluginID
    }

    public init(
        pluginID: String,
        displayName: String,
        isNativeFork: Bool,
        providers: [AgentProviderOption] = [],
        defaultProviderID: String? = nil,
        unavailableReason: String? = nil
    ) {
        self.pluginID = pluginID
        self.displayName = displayName
        self.isNativeFork = isNativeFork
        self.providers = providers
        self.defaultProviderID = defaultProviderID
        self.unavailableReason = unavailableReason
    }
}

/// Summary row for a single historical item that the user can inspect or pin
/// in the Fork panel before confirming a cross-Agent handoff.
public struct AgentHandoffPreviewItem: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case userMessage = "user_message"
        case assistantMessage = "assistant_message"
        case commandExecution = "command_execution"
        case fileChange = "file_change"
        case proposedPlan = "proposed_plan"
        case summary
        case error
        case interrupted
    }

    public let id: String
    public let sequence: Int
    public let kind: Kind
    public let summary: String
    public let timestamp: Date?
    public let defaultSelected: Bool

    public init(
        id: String,
        sequence: Int,
        kind: Kind,
        summary: String,
        timestamp: Date? = nil,
        defaultSelected: Bool
    ) {
        self.id = id
        self.sequence = sequence
        self.kind = kind
        self.summary = summary
        self.timestamp = timestamp
        self.defaultSelected = defaultSelected
    }
}

/// Read-only budget and item preview computed on the Host during `PrepareAgentFork`.
public struct AgentHandoffPreview: Codable, Sendable, Equatable {
    public let sourcePluginID: String
    public let sourceDisplayName: String
    public let totalItemCount: Int
    public let includedItemCount: Int
    public let omittedItemCount: Int
    public let estimatedBytes: Int
    public let targetMaximumInputBytes: Int
    public let truncated: Bool
    public let warnings: [String]
    public let recentItems: [AgentHandoffPreviewItem]

    public init(
        sourcePluginID: String,
        sourceDisplayName: String,
        totalItemCount: Int,
        includedItemCount: Int,
        omittedItemCount: Int,
        estimatedBytes: Int,
        targetMaximumInputBytes: Int,
        truncated: Bool,
        warnings: [String] = [],
        recentItems: [AgentHandoffPreviewItem] = []
    ) {
        self.sourcePluginID = sourcePluginID
        self.sourceDisplayName = sourceDisplayName
        self.totalItemCount = totalItemCount
        self.includedItemCount = includedItemCount
        self.omittedItemCount = omittedItemCount
        self.estimatedBytes = estimatedBytes
        self.targetMaximumInputBytes = targetMaximumInputBytes
        self.truncated = truncated
        self.warnings = warnings
        self.recentItems = recentItems
    }
}

public enum AgentHandoffDeliveryStatus: String, Codable, Sendable, Equatable {
    case delivering
    case awaitingDelivery
    case uncertain
    case failed
}

/// Published on `PaneState.handoff` for a newly launched cross-Agent target pane
/// until native acceptance is verified. Cleared once accepted.
public struct AgentHandoffPaneStatus: Codable, Sendable, Equatable {
    public let handoffID: UUID
    public let sourcePluginID: String
    public let targetPluginID: String
    public let status: AgentHandoffDeliveryStatus
    public let message: String?
    public let canRetry: Bool
    public let updatedAt: Date

    public init(
        handoffID: UUID,
        sourcePluginID: String,
        targetPluginID: String,
        status: AgentHandoffDeliveryStatus,
        message: String? = nil,
        canRetry: Bool,
        updatedAt: Date = Date()
    ) {
        self.handoffID = handoffID
        self.sourcePluginID = sourcePluginID
        self.targetPluginID = targetPluginID
        self.status = status
        self.message = message
        self.canRetry = canRetry
        self.updatedAt = updatedAt
    }
}

/// Explicit user-triggered retry for a handoff that timed out waiting for target
/// startup (e.g. workspace Trust / login dialog) before any bytes were written.
/// Uncertain deliveries are rejected by the Host and never resent automatically.
public struct RetryAgentHandoffDelivery: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage
    public let requestID: UUID
    public let handoffID: UUID
    public let paneID: String

    public init(requestID: UUID = UUID(), handoffID: UUID, paneID: String) {
        self.requestID = requestID
        self.handoffID = handoffID
        self.paneID = paneID
    }

    public var commandType: CommandType {
        .retryAgentHandoffDelivery(self)
    }
}
