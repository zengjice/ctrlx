import CtrlxNetworking
import Foundation

/// Host-side policy for detecting stalled running workflow steps and sending
/// bounded non-destructive progress check-ins before escalating to the operator.
package struct AgentWorkflowStallConfiguration: Equatable, Sendable {
    package static let defaultEnabled = true
    package static let defaultBackgroundSilenceMinutes = 5
    package static let defaultGeneralSilenceMinutes = 10
    package static let defaultMaxCheckIns = 4
    package static let minimumSilenceMinutes = 1
    package static let maximumSilenceMinutes = 240
    package static let maximumCheckIns = 10
    package static let backoffMultipliers = [1, 2, 4, 6]
    package static let maximumBackoffSilenceSeconds = TimeInterval(30 * 60)
    package static let minimumHardMaxCheckIns = 20
    package static let hardMaxCheckInMultiplier = 4

    package var isEnabled: Bool = Self.defaultEnabled
    /// Base silence before probing when the Agent already stopped waiting on background work (`hasPendingWork`).
    package var backgroundSilenceSeconds = TimeInterval(Self.defaultBackgroundSilenceMinutes * 60)
    /// Base silence before probing/escalating during ordinary active work with no hook/transcript/user progress.
    package var generalSilenceSeconds = TimeInterval(Self.defaultGeneralSilenceMinutes * 60)
    /// Maximum consecutive automatic progress check-ins without verified independent progress
    /// before escalating to user notification. Zero means alert-only (never send automatic check-in messages).
    package var maxCheckIns: Int = Self.defaultMaxCheckIns

    package init(
        isEnabled: Bool = Self.defaultEnabled,
        backgroundSilenceSeconds: TimeInterval = TimeInterval(Self.defaultBackgroundSilenceMinutes * 60),
        generalSilenceSeconds: TimeInterval = TimeInterval(Self.defaultGeneralSilenceMinutes * 60),
        maxCheckIns: Int = Self.defaultMaxCheckIns
    ) {
        self.isEnabled = isEnabled
        self.backgroundSilenceSeconds = backgroundSilenceSeconds
        self.generalSilenceSeconds = generalSilenceSeconds
        self.maxCheckIns = maxCheckIns
    }

    package func silenceThreshold(isBackgroundWait: Bool) -> TimeInterval {
        let raw = isBackgroundWait ? backgroundSilenceSeconds : generalSilenceSeconds
        return max(TimeInterval(Self.minimumSilenceMinutes * 60), raw)
    }

    /// Stepped backoff threshold when the step is still eligible to send another automatic
    /// progress check-in. Uses the base threshold when `canSendAutomaticCheckIn` is false
    /// (unanswered check-in, exhausted consecutive or step cap, alert-only mode, or protected step).
    package func silenceThreshold(
        isBackgroundWait: Bool,
        consecutiveAutomaticCheckIns: Int,
        canSendAutomaticCheckIn: Bool = true
    ) -> TimeInterval {
        let base = silenceThreshold(isBackgroundWait: isBackgroundWait)
        guard canSendAutomaticCheckIn, consecutiveAutomaticCheckIns > 0 else {
            return base
        }
        let index = min(consecutiveAutomaticCheckIns, Self.backoffMultipliers.count - 1)
        let multiplier = Double(Self.backoffMultipliers[index])
        let cap = max(base, Self.maximumBackoffSilenceSeconds)
        return min(base * multiplier, cap)
    }

    package var effectiveMaxCheckIns: Int {
        min(max(0, maxCheckIns), Self.maximumCheckIns)
    }

    /// Unresettable hard safety ceiling across all invocations of a node in the same round.
    /// Zero when automatic check-ins are disabled (`maxCheckIns == 0`).
    package var effectiveHardMaxCheckIns: Int {
        let consecutive = effectiveMaxCheckIns
        guard consecutive > 0 else { return 0 }
        return max(consecutive * Self.hardMaxCheckInMultiplier, Self.minimumHardMaxCheckIns)
    }
}

/// Multi-signal progress snapshot for a single running workflow invocation.
/// Changing any field resets the silence timer without relying on ticking TUI clocks.
package struct AgentWorkflowActivitySample: Equatable, Sendable {
    package struct TranscriptFileID: Equatable, Sendable {
        package let systemNumber: UInt64
        package let fileNumber: UInt64

        package init(systemNumber: UInt64, fileNumber: UInt64) {
            self.systemNumber = systemNumber
            self.fileNumber = fileNumber
        }
    }

    package let transcriptByteCount: UInt64?
    package let transcriptModifiedAt: Date?
    package let transcriptFileID: TranscriptFileID?
    package let lastAgentActivityAt: Date?
    package let paneInputGeneration: UInt64?
    package let stateFingerprint: String

    package init(
        transcriptByteCount: UInt64? = nil,
        transcriptModifiedAt: Date? = nil,
        transcriptFileID: TranscriptFileID? = nil,
        lastAgentActivityAt: Date? = nil,
        paneInputGeneration: UInt64? = nil,
        stateFingerprint: String = ""
    ) {
        self.transcriptByteCount = transcriptByteCount
        self.transcriptModifiedAt = transcriptModifiedAt
        self.transcriptFileID = transcriptFileID
        self.lastAgentActivityAt = lastAgentActivityAt
        self.paneInputGeneration = paneInputGeneration
        self.stateFingerprint = stateFingerprint
    }

    package static func agentActivityAt(for instance: AgentWorkflowInstance, paneState: PaneState?) -> Date? {
        guard let paneState else { return nil }
        if let identity = paneState.workspaceIdentity, !identity.isSamePane(as: instance.workspacePane) {
            return nil
        }
        return paneState.lastAgentActivityAt
    }

    /// Captures strictly pane-scoped activity signals for a bound workflow Agent.
    /// Intentionally excludes `PaneState.lastUserInteractionAt` (Room-level recency)
    /// and uses `AgentWorkflowInputGate`'s per-pane human edit generation instead.
    package static func capture(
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
            transcriptFileID: stats.fileID,
            lastAgentActivityAt: agentActivityAt(for: instance, paneState: paneState),
            paneInputGeneration: inputGate.claim(paneID: instance.paneID).generation,
            stateFingerprint: fingerprint
        )
    }

    /// Reads lightweight metadata from the transcript file without reading its contents.
    package static func transcriptStats(atPath path: String?) -> (byteCount: UInt64?, modifiedAt: Date?, fileID: TranscriptFileID?) {
        guard let path, !path.isEmpty else { return (nil, nil, nil) }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return (nil, nil, nil) }
        let fileID: TranscriptFileID? = if
            let systemNumber = (attrs[.systemNumber] as? NSNumber)?.uint64Value,
            let fileNumber = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value {
            TranscriptFileID(systemNumber: systemNumber, fileNumber: fileNumber)
        } else {
            nil
        }
        return (
            (attrs[.size] as? NSNumber)?.uint64Value,
            attrs[.modificationDate] as? Date,
            fileID
        )
    }
}
