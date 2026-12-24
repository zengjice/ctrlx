import CtrlxNetworking
import Foundation

/// Host-side policy for detecting stalled running workflow steps and sending
/// bounded non-destructive progress check-ins before escalating to the operator.
struct AgentWorkflowStallConfiguration: Equatable, Sendable {
    static let defaultEnabled = true
    static let defaultBackgroundSilenceMinutes = 5
    static let defaultGeneralSilenceMinutes = 10
    static let defaultMaxCheckIns = 2
    static let minimumSilenceMinutes = 1
    static let maximumSilenceMinutes = 240
    static let maximumCheckIns = 10

    var isEnabled: Bool = Self.defaultEnabled
    /// Silence before probing when the Agent already stopped waiting on background work (`hasPendingWork`).
    var backgroundSilenceSeconds = TimeInterval(Self.defaultBackgroundSilenceMinutes * 60)
    /// Silence before probing/escalating during ordinary active work with no hook/transcript/user progress.
    var generalSilenceSeconds = TimeInterval(Self.defaultGeneralSilenceMinutes * 60)
    /// Maximum automatic progress check-ins per running invocation before escalating to user notification.
    /// Zero means alert-only (never send automatic check-in messages).
    var maxCheckIns: Int = Self.defaultMaxCheckIns

    func silenceThreshold(isBackgroundWait: Bool) -> TimeInterval {
        let raw = isBackgroundWait ? backgroundSilenceSeconds : generalSilenceSeconds
        return max(TimeInterval(Self.minimumSilenceMinutes * 60), raw)
    }

    var effectiveMaxCheckIns: Int {
        min(max(0, maxCheckIns), Self.maximumCheckIns)
    }
}

/// Multi-signal progress snapshot for a single running workflow invocation.
/// Changing any field resets the silence timer without relying on ticking TUI clocks.
struct AgentWorkflowActivitySample: Equatable, Sendable {
    let transcriptByteCount: UInt64?
    let transcriptModifiedAt: Date?
    let lastAgentActivityAt: Date?
    let paneInputGeneration: UInt64?
    let stateFingerprint: String

    init(
        transcriptByteCount: UInt64? = nil,
        transcriptModifiedAt: Date? = nil,
        lastAgentActivityAt: Date? = nil,
        paneInputGeneration: UInt64? = nil,
        stateFingerprint: String = ""
    ) {
        self.transcriptByteCount = transcriptByteCount
        self.transcriptModifiedAt = transcriptModifiedAt
        self.lastAgentActivityAt = lastAgentActivityAt
        self.paneInputGeneration = paneInputGeneration
        self.stateFingerprint = stateFingerprint
    }

    static func agentActivityAt(for instance: AgentWorkflowInstance, paneState: PaneState?) -> Date? {
        guard let paneState else { return nil }
        if let identity = paneState.workspaceIdentity, !identity.isSamePane(as: instance.workspacePane) {
            return nil
        }
        return paneState.lastAgentActivityAt
    }

    /// Captures strictly pane-scoped activity signals for a bound workflow Agent.
    /// Intentionally excludes `PaneState.lastUserInteractionAt` (Room-level recency)
    /// and uses `AgentWorkflowInputGate`'s per-pane human edit generation instead.
    static func capture(
        for invocation: AgentWorkflowInvocation,
        instance: AgentWorkflowInstance,
        fingerprint: String,
        paneState: PaneState?,
        inputGate: AgentWorkflowInputGate
    ) -> Self {
        let stats = transcriptStats(atPath: invocation.resultTranscriptPath)
        return Self(
            transcriptByteCount: stats.byteCount,
            transcriptModifiedAt: stats.modifiedAt,
            lastAgentActivityAt: agentActivityAt(for: instance, paneState: paneState),
            paneInputGeneration: inputGate.claim(paneID: instance.paneID).generation,
            stateFingerprint: fingerprint
        )
    }

    /// Reads lightweight metadata from the transcript file without reading its contents.
    static func transcriptStats(atPath path: String?) -> (byteCount: UInt64?, modifiedAt: Date?) {
        guard let path, !path.isEmpty else { return (nil, nil) }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return (nil, nil) }
        return ((attrs[.size] as? NSNumber)?.uint64Value, attrs[.modificationDate] as? Date)
    }
}
