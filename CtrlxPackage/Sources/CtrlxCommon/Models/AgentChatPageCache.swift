import CtrlxNetworking
import Foundation

/// A short-lived display cache, never a source of action, draft or reply authority.
@MainActor
final class AgentChatPageCache {
    static let shared = AgentChatPageCache()

    private struct Entry {
        let route: String
        let epoch: UUID?
        let page: AgentChatSnapshot
        let saved = ContinuousClock.now
    }

    private var entries: [Entry] = []

    private func matches(_ page: AgentChatSnapshot, _ endpoint: AgentChatEndpoint) -> Bool {
        let instance = page.instance
        guard endpoint.isReady, endpoint.isSupported, let pane = endpoint.pane else { return false }
        return !instance.conversationID.isEmpty && instance.conversationID == endpoint.target.conversationID
            && AgentChatEndpoint.target(pane: pane) == endpoint.target
            && instance.workspacePane.isSamePane(as: pane.workspaceIdentity)
            && instance.paneID == pane.paneId && instance.pluginID == endpoint.target.pluginID
            && instance.processRuntimeID == pane.agentSession?.processRuntimeID
            && (pane.currentPath == nil || pane.currentPath == instance.workingDirectory)
    }

    func latest(for endpoint: AgentChatEndpoint) -> AgentChatSnapshot? {
        guard
            let entry = entries.first(where: { $0.route == endpoint.id }),
            entry.epoch == endpoint.generation, ContinuousClock.now - entry.saved < .seconds(120),
            matches(entry.page, endpoint) else { return nil }
        return entry.page
    }

    func save(_ state: AgentChatSnapshot, for endpoint: AgentChatEndpoint) {
        entries.removeAll { $0.route == endpoint.id || ContinuousClock.now - $0.saved >= .seconds(120) }
        guard
            matches(state, endpoint), state.historyInvalidated != true, state.historyIssue == nil,
            !state.messages.isEmpty, state.historySyncing != true else { return }
        var page = AgentChatSnapshot(hostID: state.hostID, instance: state.instance)
        page.messages = state.messages
        page.textReferences = state.textReferences
        page.olderPageBeforeID = state.olderPageBeforeID
        page.historyRevision = state.historyRevision
        page.historyGeneration = state.historyGeneration
        page.historyPageID = state.historyPageID
        entries.insert(.init(route: endpoint.id, epoch: endpoint.generation, page: page), at: 0)
        if entries.count > 8 {
            entries.removeLast()
        }
    }
}
