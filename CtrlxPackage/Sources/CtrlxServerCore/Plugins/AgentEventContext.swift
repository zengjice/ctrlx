import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Host-created evidence, never decoded from plugin JSON. Each sink checks it
/// again after actor hops, including the automatic-response path.
package struct AgentEventContext: Sendable {
    @TaskLocal package static var current: AgentEventContext?

    package let binding: AgentProcessBinding
    package let conversationID: String
    package let completionTurn: PluginWorkflowTurn?

    package init(binding: AgentProcessBinding, conversationID: String, completionTurn: PluginWorkflowTurn? = nil) {
        self.binding = binding
        self.conversationID = conversationID
        self.completionTurn = completionTurn
    }

    package func matches(_ pane: PaneState?, runtimeID: (String) -> String?) -> Bool {
        guard let pane else { return false }
        return pane.paneId == binding.paneID
            && binding.workspacePane.isSamePane(as: pane.workspaceIdentity)
            && pane.agentSession?.pluginID == binding.pluginID
            && pane.agentSession?.processRuntimeID == binding.runtimeID
            && pane.claudeSessionID == conversationID
            && runtimeID(binding.processID) == binding.runtimeID
    }
}

/// Only native start/submit events may change conversation. Within one live
/// process, a retired conversation cannot be resurrected by a delayed event.
package struct AgentConversationEvidence {
    package var runtimeID: String
    package var conversationID: String
    package var retired: Set<String> = []
    package var latestSource: PluginIngressPeer.Process?
    package var latestSequence: UInt64?
    package var submittedTurnID: UUID?
    package var completedNativeStateRevision: Int?

    package mutating func switchConversation(to sessionID: String) {
        retired.insert(conversationID)
        conversationID = sessionID
        submittedTurnID = nil
        completedNativeStateRevision = nil
    }

    package func acceptsNativeStateObservation(_ revision: Int) -> Bool {
        revision >= 0 && (completedNativeStateRevision.map { revision > $0 } ?? true)
    }

    package func acceptsWorkingObservation(_ revision: Int) -> Bool {
        acceptsNativeStateObservation(revision)
    }

    package mutating func completedNativeState(_ revision: Int) {
        guard revision >= 0 else { return }
        completedNativeStateRevision = max(revision, completedNativeStateRevision ?? revision)
    }

    package mutating func accept(
        _ event: PluginEvent,
        nativeConversationID: String?,
        source: PluginIngressPeer.Process? = nil,
        recordSequence: Bool = true
    ) -> Bool {
        guard nativeConversationID == nil || nativeConversationID == event.sessionID else { return false }
        let sameSource = source != nil && source?.runtimeID == latestSource?.runtimeID
        // A resident bridge keeps its counter across extension reloads. Once
        // observed, missing/replayed sequence values cannot downgrade that proof.
        if sameSource, let latestSequence {
            guard let sequence = event.sourceSequence, sequence > latestSequence else { return false }
        }
        let freshBridgeEvent = sameSource && latestSequence != nil && event.sourceSequence != nil
        let verifiedConversation = nativeConversationID == event.sessionID
        let older = source.flatMap { incoming in latestSource.map {
            incoming.startSeconds < $0.startSeconds || (incoming.startSeconds == $0.startSeconds && incoming.startMicroseconds < $0.startMicroseconds)
        }} ?? false
        if event.sessionID == conversationID {
            recordAcceptedSource(source, sequence: event.sourceSequence, older: older, sameSource: sameSource, recordSequence: recordSequence)
            return true
        }
        guard verifiedConversation || !older else { return false }
        // A new kernel-observed hook process can prove an explicit native resume.
        // A resident bridge instead proves a new native session switch using
        // its ordered event counter. Codex also has open-rollout evidence.
        let freshHook = source.flatMap { incoming in latestSource.map {
            incoming.startSeconds > $0.startSeconds || (incoming.startSeconds == $0.startSeconds && incoming.startMicroseconds > $0.startMicroseconds)
        }} ?? false
        guard
            verifiedConversation || (
                (!retired.contains(event.sessionID) || freshHook || freshBridgeEvent)
                    && (event.conversationStarted == true || event.workflow?.kind == .submitted)
            ) else { return false }
        switchConversation(to: event.sessionID)
        recordAcceptedSource(source, sequence: event.sourceSequence, older: older, sameSource: sameSource, recordSequence: recordSequence)
        return true
    }

    private mutating func recordAcceptedSource(
        _ source: PluginIngressPeer.Process?,
        sequence: UInt64?,
        older: Bool,
        sameSource: Bool,
        recordSequence: Bool
    ) {
        guard !older, let source else { return }
        if recordSequence {
            latestSource = source
            latestSequence = sequence
        } else if !sameSource {
            latestSource = source
            latestSequence = nil
        }
    }
}
