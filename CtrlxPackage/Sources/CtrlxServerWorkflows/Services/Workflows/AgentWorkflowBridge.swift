import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

package struct AgentWorkflowBridgeEvidence: Codable, Equatable, Sendable {
    /// These CLIs allocate their first native conversation only after input.
    /// Binding still requires the authenticated writer and exact delivered text.
    package static func createsConversationOnFirstInput(pluginID: String) -> Bool {
        CodexProcessSessionReader.supports(pluginID: pluginID) || pluginID == "opencode" || pluginID == "antigravity"
    }

    /// Codex and Antigravity emit their first native hook (SessionStart /
    /// PreInvocation) only after the first prompt is submitted. Receipt and
    /// completion verification still require this process's observed evidence.
    package static func defersHookUntilFirstPrompt(pluginID: String) -> Bool {
        CodexProcessSessionReader.supports(pluginID: pluginID) || pluginID == "antigravity"
    }

    package let pluginID: String
    package let conversationID: String
    package let paneID: String
    package let processID: Int32
    package let processRuntimeID: String
    package let version: Int

    /// Hook protocol support belongs to this process runtime. Conversation
    /// identity and task authority are verified separately for each invocation.
    package func matchesProcess(_ instance: AgentWorkflowInstance) -> Bool {
        pluginID == instance.pluginID
            && paneID == instance.paneID && processID == instance.processID
            && processRuntimeID == instance.processRuntimeID
    }

    package var issue: String? {
        guard version != PluginWorkflowHook.bridgeVersion else { return nil }
        return "This Agent's hook does not support the current workflow protocol. Update its CtrlX plugin and restart the Agent."
    }
}

extension AgentWorkflowStore {
    package func recordQuestion(_ event: PluginEvent, peer: PluginIngressPeer) throws {
        let archive = try load()
        guard
            var instance = archive.instances.first(where: {
                $0.pluginID == event.pluginID && $0.paneID == event.tmuxPane
                    && peer.contains(processID: $0.processID, runtimeID: $0.processRuntimeID)
            }) else { return }
        instance.conversationID = event.sessionID
        for run in archive.runs where !run.status.isTerminal && run.instances.contains(where: { $0.matchesProcess(instance) }) {
            let observed = instance
            try update(runID: run.id) { $0.recordQuestion(instance: observed) }
        }
    }

    package func clearResolvedQuestion(_ event: PluginEvent, peer: PluginIngressPeer) throws {
        let archive = try load()
        guard
            var instance = archive.instances.first(where: {
                $0.pluginID == event.pluginID && $0.paneID == event.tmuxPane
                    && peer.contains(processID: $0.processID, runtimeID: $0.processRuntimeID)
            }) else { return }
        instance.conversationID = event.sessionID
        try clearResolvedQuestion(for: instance)
    }

    package func clearResolvedQuestion(for instance: AgentWorkflowInstance) throws {
        let archive = try load()
        for run in archive.runs where !run.status.isTerminal && run.instances.contains(where: { $0.matchesBinding(instance) }) {
            try update(runID: run.id) { $0.clearResolvedQuestion(instance: instance) }
        }
    }

    package func bridgeIssue(for instance: AgentWorkflowInstance, allowsFirstSubmission: Bool = false) throws -> String? {
        guard let evidence = try load().bridgeEvidence?.first(where: { $0.matchesProcess(instance) }) else {
            // Codex and Antigravity start hooks on their first prompt, including after resume.
            // Receipt and completion checks still require this process's evidence.
            if allowsFirstSubmission, AgentWorkflowBridgeEvidence.defersHookUntilFirstPrompt(pluginID: instance.pluginID) {
                return nil
            }
            return "This Agent has not confirmed its workflow hook. Update its CtrlX plugin, then restart the Agent or submit a normal prompt before starting a workflow."
        }
        return evidence.issue
    }

    package func hasBridgeObservation(_ event: PluginEvent, peer: PluginIngressPeer) throws -> Bool {
        try load().bridgeEvidence?.contains {
            $0.pluginID == event.pluginID && $0.conversationID == event.sessionID
                && $0.paneID == event.tmuxPane && $0.version == event.workflowBridgeVersion
                && peer.contains(processID: $0.processID, runtimeID: $0.processRuntimeID)
        } == true
    }

    /// The caller resolves the Agent root from the current process snapshot.
    /// SessionStart may arrive before the native conversation enters the catalog.
    @discardableResult
    package func recordBridge(_ event: PluginEvent, processID: Int32, runtimeID: String, peer: PluginIngressPeer) throws -> Bool {
        guard
            let version = event.workflowBridgeVersion, version >= 0,
            let paneID = event.tmuxPane, !paneID.isEmpty,
            !event.pluginID.isEmpty, !event.sessionID.isEmpty,
            peer.contains(processID: processID, runtimeID: runtimeID) else { return false }
        let evidence = AgentWorkflowBridgeEvidence(
            pluginID: event.pluginID, conversationID: event.sessionID, paneID: paneID,
            processID: processID, processRuntimeID: runtimeID, version: version
        )
        var updated = try load()
        var entries = updated.bridgeEvidence ?? []
        if let index = entries.firstIndex(where: { $0.paneID == paneID }) {
            guard entries[index] != evidence else { return true }
            entries[index] = evidence
        } else {
            entries.append(evidence)
        }
        updated.bridgeEvidence = entries
        if let issue = evidence.issue {
            for index in updated.runs.indices where !updated.runs[index].status.isTerminal
                && updated.runs[index].instances.contains(where: { evidence.matchesProcess($0) }) {
                var execution = try AgentWorkflowExecution(validating: updated.runs[index])
                execution.pause(reason: issue)
                updated.runs[index] = execution.run
            }
        }
        try commit(updated)
        return true
    }
}
