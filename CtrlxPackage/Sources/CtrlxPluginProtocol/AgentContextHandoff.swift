import Foundation

/// A normalized, provider-neutral history item exported from a verified native
/// Agent conversation for cross-Agent handoff.
public struct AgentHandoffItem: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case userMessage = "user_message"
        case assistantMessage = "assistant_message"
        case commandExecution = "command_execution"
        case fileChange = "file_change"
        case proposedPlan = "proposed_plan"
        case summary
        case error
        case interrupted
    }

    public enum Role: String, Codable, Sendable {
        case user
        case assistant
    }

    public let id: String
    public let sequence: Int
    public let kind: Kind
    public let role: Role
    public let text: String
    public let timestamp: Date?
    public let nativeTurnID: String?
    public let sourcePluginID: String?
    public let sourceConversationID: String?
    public let exitCode: Int?
    public let filePaths: [String]?
    public let status: String?
    /// Preserve the native identity when a merged chain renames a display ID.
    public let nativeItemID: String?

    public init(
        id: String,
        sequence: Int,
        kind: Kind,
        role: Role,
        text: String,
        timestamp: Date? = nil,
        nativeTurnID: String? = nil,
        sourcePluginID: String? = nil,
        sourceConversationID: String? = nil,
        exitCode: Int? = nil,
        filePaths: [String]? = nil,
        status: String? = nil,
        nativeItemID: String? = nil
    ) {
        self.id = id
        self.sequence = sequence
        self.kind = kind
        self.role = role
        self.text = text
        self.timestamp = timestamp
        self.nativeTurnID = nativeTurnID
        self.sourcePluginID = sourcePluginID
        self.sourceConversationID = sourceConversationID
        self.exitCode = exitCode
        self.filePaths = filePaths
        self.status = status
        self.nativeItemID = nativeItemID
    }

    /// Stable cross-hop identity key used to deduplicate merged handoff chains.
    public var deduplicationKey: String {
        "\(sourcePluginID ?? "")\u{1F}\(sourceConversationID ?? "")\u{1F}\(nativeItemID ?? id)"
    }

    public func withID(_ newID: String) -> Self {
        Self(
            id: newID,
            sequence: sequence,
            kind: kind,
            role: role,
            text: text,
            timestamp: timestamp,
            nativeTurnID: nativeTurnID,
            sourcePluginID: sourcePluginID,
            sourceConversationID: sourceConversationID,
            exitCode: exitCode,
            filePaths: filePaths,
            status: status,
            nativeItemID: nativeItemID ?? id
        )
    }

    public func withSequence(_ newSequence: Int) -> Self {
        Self(
            id: id,
            sequence: newSequence,
            kind: kind,
            role: role,
            text: text,
            timestamp: timestamp,
            nativeTurnID: nativeTurnID,
            sourcePluginID: sourcePluginID,
            sourceConversationID: sourceConversationID,
            exitCode: exitCode,
            filePaths: filePaths,
            status: status,
            nativeItemID: nativeItemID
        )
    }

    public func withText(_ newText: String) -> Self {
        Self(
            id: id,
            sequence: sequence,
            kind: kind,
            role: role,
            text: newText,
            timestamp: timestamp,
            nativeTurnID: nativeTurnID,
            sourcePluginID: sourcePluginID,
            sourceConversationID: sourceConversationID,
            exitCode: exitCode,
            filePaths: filePaths,
            status: status,
            nativeItemID: nativeItemID
        )
    }

    public static func commandExecutionText(command: String, exitCode: Int?, output: String?) -> String {
        var lines = ["Command: \(command)"]
        if let exitCode {
            lines.append("Exit code: \(exitCode)")
        }
        if let output, !output.isEmpty {
            lines.append(output)
        }
        return lines.joined(separator: "\n")
    }

    public static func fileChangeText(paths: [String]) -> String {
        "File change: \(paths.joined(separator: ", "))"
    }
}

/// Durable file-level evidence captured while exporting native conversation history.
public struct AgentHandoffFileEvidence: Codable, Equatable, Sendable {
    public let path: String
    public let byteCount: UInt64
    public let modifiedAt: Date?
    public let contentSHA256: String
    public let cursor: String?

    public init(
        path: String,
        byteCount: UInt64,
        modifiedAt: Date?,
        contentSHA256: String,
        cursor: String? = nil
    ) {
        self.path = path
        self.byteCount = byteCount
        self.modifiedAt = modifiedAt
        self.contentSHA256 = contentSHA256
        self.cursor = cursor
    }
}

/// Lightweight pre-compaction user prompt digest retained across native
/// compaction boundaries so multi-hop chain merging (`A -> B (compact) -> C`)
/// can still cryptographically verify an earlier CtrlX handoff submission.
/// When compaction truncated a retained user message in place, `itemID` identifies
/// that surviving item in `AgentHandoffExport.items` so `mergeChainResult` replaces
/// it instead of duplicating both histories.
public struct AgentHandoffUserDigest: Codable, Equatable, Sendable {
    public let promptSHA256: String
    public let nativeTurnID: String?
    public let timestamp: Date?
    public let sourcePluginID: String?
    public let sourceConversationID: String?
    public let itemID: String?

    public init(
        promptSHA256: String,
        nativeTurnID: String? = nil,
        timestamp: Date? = nil,
        sourcePluginID: String? = nil,
        sourceConversationID: String? = nil,
        itemID: String? = nil
    ) {
        self.promptSHA256 = promptSHA256
        self.nativeTurnID = nativeTurnID
        self.timestamp = timestamp
        self.sourcePluginID = sourcePluginID
        self.sourceConversationID = sourceConversationID
        self.itemID = itemID
    }
}

/// Verified full-session or incremental export returned by a native Agent plugin.
public struct AgentHandoffExport: Equatable, Sendable {
    public let pluginID: String
    public let conversationID: String
    public let items: [AgentHandoffItem]
    public let evidence: AgentHandoffFileEvidence
    public let omittedAtSource: Int
    public let preCompactionUserDigests: [AgentHandoffUserDigest]
    public let contextUsage: AgentContextUsage?
    /// Native ancestors whose copied history was verified in this export.
    public let inheritedConversationIDs: Set<String>

    /// Capture before merging portable handoff history into this native export.
    public var nativeFrontier: AgentHandoffItem? {
        items.last {
            $0.sourcePluginID == pluginID && !$0.id.hasPrefix("handoff:") &&
                ($0.sourceConversationID == conversationID || $0.sourceConversationID.map(inheritedConversationIDs.contains) == true)
        }
    }

    public init(
        pluginID: String,
        conversationID: String,
        items: [AgentHandoffItem],
        evidence: AgentHandoffFileEvidence,
        omittedAtSource: Int = 0,
        preCompactionUserDigests: [AgentHandoffUserDigest] = [],
        contextUsage: AgentContextUsage? = nil,
        inheritedConversationIDs: Set<String> = []
    ) {
        self.pluginID = pluginID
        self.conversationID = conversationID
        self.items = items
        self.evidence = evidence
        self.omittedAtSource = omittedAtSource
        self.preCompactionUserDigests = preCompactionUserDigests
        self.contextUsage = contextUsage
        self.inheritedConversationIDs = inheritedConversationIDs
    }
}

/// Optional native capability for exporting a verified conversation into
/// normalized handoff records. Sidecars keep the existing PluginCore contract.
public protocol AgentContextExporting: PluginCore {
    /// Read-only display may follow a live transcript. It must never relax the
    /// idle/finality checks used by handoff or Workflow completion verification.
    func exportChatHistory(
        sessionID: String, projectPath: String, invocation: AgentResumeInvocation?
    ) async throws -> AgentHandoffExport

    func exportHandoffHistory(
        sessionID: String,
        projectPath: String,
        invocation: AgentResumeInvocation?,
        afterCursor: String?
    ) async throws -> AgentHandoffExport
}

public extension AgentContextExporting {
    func exportChatHistory(
        sessionID: String, projectPath: String, invocation: AgentResumeInvocation?
    ) async throws -> AgentHandoffExport {
        try await exportHandoffHistory(sessionID: sessionID, projectPath: projectPath, invocation: invocation, afterCursor: nil)
    }

    func exportHandoffHistory(
        sessionID: String,
        projectPath: String,
        invocation: AgentResumeInvocation? = nil
    ) async throws -> AgentHandoffExport {
        try await exportHandoffHistory(
            sessionID: sessionID,
            projectPath: projectPath,
            invocation: invocation,
            afterCursor: nil
        )
    }
}

public struct AgentHandoffExportError: Error, LocalizedError, Equatable, Sendable {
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
