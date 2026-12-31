import CtrlxServerCore
import CtrlxNetworking
import Foundation

package struct OrbieCachedTabModel: Equatable, Sendable {
    package let pluginID: String
    package let runtimeID: String
    package let conversationID: String
    package let selection: AgentModelSelection

    package init(pluginID: String, runtimeID: String, conversationID: String, selection: AgentModelSelection) {
        self.pluginID = pluginID
        self.runtimeID = runtimeID
        self.conversationID = conversationID
        self.selection = selection
    }

    package func matching(_ instance: AgentWorkflowInstance) -> AgentModelSelection? {
        guard
            !conversationID.isEmpty,
            pluginID == instance.pluginID,
            runtimeID == instance.processRuntimeID,
            conversationID == instance.conversationID else {
            return nil
        }
        return selection
    }
}

/// Directory and history only. The caller chooses which tabs matter.
package enum OrbieTabs {
    package struct Tab: Encodable {
        package let id: String
        package let room: String
        package let windowID: UUID
        package let title: String
        package let customDescription: String?
        package let directory: String
        package let pluginID: String
        package let state: String
        package let lastActivityAt: Date?
        package let associated: Bool
        package let runtimeID: String
        package let conversationID: String
        package let modelSelection: AgentModelSelection?
        package let inOrbieRoom: Bool
        package let gitWorktreePath: String?
        package let gitBranch: String?
    }

    private struct Turn: Encodable {
        package let id: UUID
        package let createdAt: Date?
        package let text: String
        package let answer: String?
        package let pending: Bool
        package let issue: String?
        package let truncated: Bool

        package init(_ message: RichChatMessage, createdAt: Date?) {
            self.id = message.id
            self.createdAt = createdAt
            self.text = OrbieAgentCatalog.replyExcerpt(message.text)
            self.answer = message.answer.map(OrbieAgentCatalog.replyExcerpt)
            self.pending = message.pending
            self.issue = message.issue.map { OrbieAgentCatalog.bounded($0, bytes: 1_024) }
            self.truncated = text != message.text || answer != message.answer || issue != message.issue
        }
    }

    private static func id(_ instance: AgentWorkflowInstance) -> String {
        "\(instance.hostID.uuidString)/\(instance.agentID.paneID.uuidString)"
    }

    package static func matchesDirectory(_ panePath: String?, _ workingDirectory: String) -> Bool {
        guard let panePath, !panePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let normalizedPane = AgentWorkflowDirectoryPath.normalize(panePath)
        let normalizedWorking = AgentWorkflowDirectoryPath.normalize(workingDirectory)
        return !normalizedPane.isEmpty && normalizedPane == normalizedWorking
    }

    package static func list(_ p: [String: JSONValue], caller: AgentWorkflowInstance, instances: [AgentWorkflowInstance], panes: [String: PaneState], models: [String: OrbieCachedTabModel] = [:], index: OrbiterIndex) throws -> [Tab] {
        try OrbieAPIParameters.only(p, ["room", "limit", "offset"])
        let room = try p["room"].map { _ in try OrbieAPIParameters.string(p, "room") }
        guard
            p["limit"] == nil || (1...50).contains(p["limit"]?.intValue ?? -1),
            p["offset"] == nil || (0...100_000).contains(p["offset"]?.intValue ?? -1) else {
            throw AgentWorkflowError("Use limit 1–50 and a nonnegative offset.")
        }
        let associated = Set(index.agents.compactMap(\.agentID))
        return instances.compactMap { instance -> Tab? in
            guard
                instance.agentID != caller.agentID, instance.hostID == caller.hostID,
                let pane = panes[instance.paneID], instance.workspacePane.isSamePane(as: pane.workspaceIdentity),
                room == nil || pane.sessionName == room else { return nil }
            let directoryMatches = matchesDirectory(pane.currentPath, instance.workingDirectory)
            return Tab(
                id: id(instance), room: pane.sessionName, windowID: instance.workspacePane.windowID,
                title: pane.windowName, customDescription: pane.customDescription, directory: instance.workingDirectory,
                pluginID: instance.pluginID, state: instance.readiness.rawValue, lastActivityAt: pane.lastAgentActivityAt,
                associated: associated.contains(instance.agentID), runtimeID: instance.processRuntimeID, conversationID: instance.conversationID,
                modelSelection: models[instance.paneID]?.matching(instance),
                inOrbieRoom: pane.orbieHostID == caller.hostID,
                gitWorktreePath: directoryMatches ? pane.gitWorktreePath : nil,
                gitBranch: directoryMatches ? pane.gitBranch : nil
            )
        }.sorted { ($0.room, $0.title, $0.id) < ($1.room, $1.title, $1.id) }
    }

    package static func content(
        _ p: [String: JSONValue], caller: AgentWorkflowInstance, instances: [AgentWorkflowInstance],
        inspect: @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance,
        history: @Sendable (AgentWorkflowInstance, UUID?) async throws -> ChatIndexPage
    ) async throws -> [String: JSONValue] {
        try OrbieAPIParameters.only(p, ["id", "conversationID", "runtimeID", "before", "limit"])
        let target = try OrbieAPIParameters.string(p, "id")
        let conversation = try OrbieAPIParameters.string(p, "conversationID")
        let runtime = try OrbieAPIParameters.string(p, "runtimeID")
        let before = try p["before"].map { _ in try OrbieAPIParameters.uuid(p, "before") }
        let limit = p["limit"]?.intValue ?? 6
        guard (1...AgentChatWire.pageSize).contains(limit), p["limit"] == nil || p["limit"]?.intValue != nil else {
            throw AgentWorkflowError("Use limit 1–12.")
        }
        guard
            let selected = instances.first(where: { id($0) == target }), selected.hostID == caller.hostID,
            selected.agentID != caller.agentID, selected.conversationID == conversation,
            selected.processRuntimeID == runtime, AgentChatWire.engineIDs.contains(selected.pluginID) else {
            throw AgentWorkflowError("Choose a current Agent conversation from tabs list.")
        }
        let current = try await inspect(selected)
        guard current.matchesBinding(selected), current.workingDirectory == selected.workingDirectory else {
            throw AgentWorkflowError("The Agent tab changed. Refresh tabs list.")
        }
        let page = try await history(current, before)
        // Both ends can change while the native history is being read.
        let latest = try await inspect(current)
        guard
            current.matchesBinding(latest), current.workingDirectory == latest.workingDirectory,
            try await inspect(caller).matchesBinding(caller) else {
            throw AgentWorkflowError("The Agent or Orbie changed while reading the conversation.")
        }
        guard !page.invalidAnchor else { throw AgentWorkflowError("The page cursor is stale. Read the latest page again.") }
        let rows = page.messages.suffix(limit)
        let older = page.hasEarlier || page.messages.count > rows.count
        return try [
            "id": .string(target), "conversationID": .string(conversation), "runtimeID": .string(runtime),
            "directory": .string(current.workingDirectory),
            "messages": .array(rows.map { try OrbieAPIParameters.encode(Turn($0, createdAt: page.inputDates[$0.id])) }),
            "olderPageBeforeID": older ? rows.first.map { .string($0.id.uuidString) } ?? .null : .null,
            "syncing": .bool(page.syncing), "issue": page.issue.map(JSONValue.string) ?? .null,
        ]
    }
}
