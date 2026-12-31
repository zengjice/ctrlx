import CtrlxNetworking
import Foundation

/// A short-lived display cache, never a source of action, draft or reply authority.
@MainActor
final package class AgentChatPageCache {
    package static let shared = AgentChatPageCache()

    private struct Entry {
        package let route: String
        package let epoch: UUID?
        package let page: AgentChatSnapshot
        package let saved = ContinuousClock.now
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

    package func latest(for endpoint: AgentChatEndpoint) -> AgentChatSnapshot? {
        guard
            let entry = entries.first(where: { $0.route == endpoint.id }),
            entry.epoch == endpoint.generation, ContinuousClock.now - entry.saved < .seconds(120),
            matches(entry.page, endpoint) else { return nil }
        return entry.page
    }

    package func save(_ state: AgentChatSnapshot, for endpoint: AgentChatEndpoint) {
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

/// Typed 120-second display cache shared by live and saved role pages.
/// Never grants send, file, form, or read-acknowledgement authority.
@MainActor
final public class ChatPageCache {
    public static let shared = ChatPageCache()

    public struct LiveBinding: Hashable, Sendable {
        public let serverID: String
        public let paneID: UUID
        public let pluginID: String
        public let processID: Int32
        public let runtimeID: String
        public let conversationID: String
        public let workingDirectory: String

        public init(_ instance: AgentWorkflowInstance) {
            self.serverID = instance.workspacePane.serverID
            self.paneID = instance.workspacePane.paneID
            self.pluginID = instance.pluginID
            self.processID = instance.processID
            self.runtimeID = instance.processRuntimeID
            self.conversationID = instance.conversationID
            self.workingDirectory = instance.workingDirectory
        }
    }

    public struct Key: Hashable, Sendable {
        public let route: String
        public let generation: UUID?
        public let hostID: UUID
        public let conversationID: String
        public let creationID: UUID?
        public let source: OrbieChatHistorySource
        public let cursor: UUID?
        public let liveBinding: LiveBinding?

        public init(
            route: String,
            generation: UUID?,
            hostID: UUID,
            conversationID: String,
            creationID: UUID?,
            source: OrbieChatHistorySource,
            cursor: UUID?,
            liveBinding: LiveBinding?
        ) {
            self.route = route
            self.generation = generation
            self.hostID = hostID
            self.conversationID = conversationID
            self.creationID = creationID
            self.source = source
            self.cursor = cursor
            self.liveBinding = liveBinding
        }
    }

    public struct CachedPage: Sendable {
        public let messages: [RichChatMessage]
        public let textReferences: [AgentChatTextReference]
        public let olderCursor: UUID?
        public let newerCursor: UUID?
        public let historyRevision: UUID?
        public let historyGeneration: UUID?
        public let historyPageID: UUID?

        public init(
            messages: [RichChatMessage],
            textReferences: [AgentChatTextReference],
            olderCursor: UUID?,
            newerCursor: UUID?,
            historyRevision: UUID?,
            historyGeneration: UUID?,
            historyPageID: UUID?
        ) {
            self.messages = messages
            self.textReferences = textReferences
            self.olderCursor = olderCursor
            self.newerCursor = newerCursor
            self.historyRevision = historyRevision
            self.historyGeneration = historyGeneration
            self.historyPageID = historyPageID
        }
    }

    public struct RememberedBinding: Sendable {
        public let hostID: UUID
        public let creationID: UUID?
        public let instance: AgentWorkflowInstance?

        public init(hostID: UUID, creationID: UUID?, instance: AgentWorkflowInstance?) {
            self.hostID = hostID
            self.creationID = creationID
            self.instance = instance
        }
    }

    private struct Entry {
        package let key: Key
        package let page: CachedPage
        package let saved = ContinuousClock.now
    }

    private struct BindingEntry {
        package let route: String
        package let generation: UUID
        package let binding: RememberedBinding
        package let saved = ContinuousClock.now
    }

    private var entries: [Entry] = []
    private var bindings: [BindingEntry] = []

    public init() { }

    public static func matches(_ instance: AgentWorkflowInstance, pane: PaneState) -> Bool {
        let sameConversation = instance.conversationID.isEmpty
            ? (pane.claudeSessionID?.isEmpty != false)
            : (pane.claudeSessionID == instance.conversationID)
        return instance.workspacePane.isSamePane(as: pane.workspaceIdentity)
            && instance.paneID == pane.paneId
            && pane.agentSession?.pluginID == instance.pluginID
            && pane.agentSession?.processRuntimeID == instance.processRuntimeID
            && sameConversation
            && (pane.currentPath == nil || pane.currentPath == instance.workingDirectory)
    }

    public func page(for key: Key) -> CachedPage? {
        guard let entry = entries.first(where: { $0.key == key }), ContinuousClock.now - entry.saved < .seconds(120) else {
            return nil
        }
        return entry.page
    }

    public func save(_ page: CachedPage, for key: Key) {
        entries.removeAll { $0.key == key || ContinuousClock.now - $0.saved >= .seconds(120) }
        guard !page.messages.isEmpty else { return }
        entries.insert(.init(key: key, page: page), at: 0)
        if entries.count > 16 {
            entries.removeLast()
        }
    }

    public func binding(route: String, generation: UUID, expectedHostID: UUID?) -> RememberedBinding? {
        guard
            let entry = bindings.first(where: { $0.route == route && $0.generation == generation }),
            ContinuousClock.now - entry.saved < .seconds(120),
            expectedHostID == nil || entry.binding.hostID == expectedHostID else {
            return nil
        }
        return entry.binding
    }

    public func rememberBinding(route: String, generation: UUID, hostID: UUID, creationID: UUID?, instance: AgentWorkflowInstance?) {
        bindings.removeAll { ($0.route == route && $0.generation == generation) || ContinuousClock.now - $0.saved >= .seconds(120) }
        bindings.insert(.init(route: route, generation: generation, binding: .init(hostID: hostID, creationID: creationID, instance: instance)), at: 0)
        if bindings.count > 16 {
            bindings.removeLast()
        }
    }

    public func clearBinding(route: String, generation: UUID) {
        bindings.removeAll { ($0.route == route && $0.generation == generation) || ContinuousClock.now - $0.saved >= .seconds(120) }
    }
}
