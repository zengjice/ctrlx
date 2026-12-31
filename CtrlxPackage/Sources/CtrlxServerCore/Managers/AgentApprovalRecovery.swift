import CtrlxCore
import CtrlxNetworking
import Dependencies
import Foundation
import Logging

/// Small Host-local recovery journal. Saved data can restore a warning, never
/// authorize input. A live hook must prove its owner again to obtain a decision.
@MainActor
final package class AgentApprovalRecovery {
    package struct Owner: Codable, Equatable {
        package let workspace: WorkspacePaneIdentity
        package let pluginID: String
        package let processID: String
        package let runtimeID: String

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.workspace.isSamePane(as: rhs.workspace) && lhs.pluginID == rhs.pluginID
                && lhs.processID == rhs.processID && lhs.runtimeID == rhs.runtimeID
        }

        package init(workspace: WorkspacePaneIdentity, pluginID: String, processID: String, runtimeID: String) {
            self.workspace = workspace
            self.pluginID = pluginID
            self.processID = processID
            self.runtimeID = runtimeID
        }

        package init(_ binding: AgentProcessBinding) {
            self.init(
                workspace: binding.workspacePane,
                pluginID: binding.pluginID,
                processID: binding.processID,
                runtimeID: binding.runtimeID
            )
        }
    }

    package struct Request: Codable {
        package let id: String
        package let fingerprint: String
        package let bridgeRuntimeID: String
        package let conversationID: String
        package let toolID: String?
        package let toolFingerprint: String?
        package let receivedAt: Date
        package let decidedAt: Date
        package let allowed: Bool
        package var completedAt: Date?
        package var resolution: String?
    }

    package struct Entry: Codable {
        package let owner: Owner
        package var yolo: Bool
        package var updatedAt: Date
        package var requests: [Request] = []
    }

    @Dependency(PreferencesService.self) private var preferences
    private let logger = Logger(label: "com.ctrlx.approval-recovery")
    private static let key = "agent.processApprovalRecovery.v1"
    private var entries: [Entry]

    package init() {
        @Dependency(PreferencesService.self) var preferences
        self.entries = preferences.data(Self.key).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    package func restored(_ binding: AgentProcessBinding) -> Entry? {
        entries.first { $0.owner == Owner(binding) }
    }

    package func saveYolo(_ enabled: Bool, binding: AgentProcessBinding) {
        let owner = Owner(binding)
        if let index = entries.firstIndex(where: { $0.owner == owner }) {
            entries[index].yolo = enabled
            entries[index].updatedAt = Date()
        } else {
            // A new process in this workspace replaces the retired process's data.
            entries.removeAll { $0.owner.workspace.isSamePane(as: owner.workspace) }
            entries.append(.init(owner: owner, yolo: enabled, updatedAt: Date()))
        }
        persist()
    }

    package func decide(_ request: NativePermissionRequest, binding: AgentProcessBinding, conversationID: String, enabled: Bool, yolo: Bool, receivedAt: Date = Date()) -> Bool {
        saveYolo(yolo, binding: binding)
        guard let index = entries.firstIndex(where: { $0.owner == Owner(binding) }) else { return false }
        if let previous = entries[index].requests.first(where: { $0.id == request.id }) {
            return previous.fingerprint == request.fingerprint
                && previous.bridgeRuntimeID == request.bridgeRuntimeID
                && previous.conversationID == conversationID && previous.completedAt == nil
                && previous.allowed && enabled
        }
        entries[index].requests.append(.init(
            id: request.id, fingerprint: request.fingerprint, bridgeRuntimeID: request.bridgeRuntimeID,
            conversationID: conversationID, toolID: request.toolID, toolFingerprint: request.toolFingerprint, receivedAt: receivedAt,
            decidedAt: Date(), allowed: enabled
        ))
        entries[index].requests = Array(entries[index].requests.suffix(16))
        persist()
        return enabled
    }

    @discardableResult
    package func complete(binding: AgentProcessBinding, conversationID: String, toolID: String? = nil, toolFingerprint: String? = nil, turnEnded: Bool = false) -> [String] {
        guard let index = entries.firstIndex(where: { $0.owner == Owner(binding) }) else { return [] }
        let candidates = entries[index].requests.indices.filter {
            let item = entries[index].requests[$0]
            return item.conversationID == conversationID && item.completedAt == nil
                && (turnEnded || (toolID != nil && item.toolID == toolID)
                    || (toolFingerprint != nil && item.toolFingerprint == toolFingerprint))
        }
        // Identical parallel calls are ambiguous without native tool IDs. Keep
        // their recovery warning until the native turn completes.
        guard !candidates.isEmpty, turnEnded || candidates.count == 1 else { return [] }
        for request in candidates {
            entries[index].requests[request].completedAt = Date()
            entries[index].requests[request].resolution = turnEnded ? "turn-ended" : "matching-tool-result"
        }
        persist()
        return candidates.map { entries[index].requests[$0].id }
    }

    package func retireOtherConversations(binding: AgentProcessBinding, keeping conversationID: String) {
        guard let index = entries.firstIndex(where: { $0.owner == Owner(binding) }) else { return }
        var changed = false
        for request in entries[index].requests.indices where entries[index].requests[request].conversationID != conversationID && entries[index].requests[request].completedAt == nil {
            entries[index].requests[request].completedAt = Date()
            entries[index].requests[request].resolution = "conversation-changed"
            changed = true
        }
        if changed {
            persist()
        }
    }

    package func remove(owner: Owner) {
        let before = entries.count
        entries.removeAll { $0.owner == owner }
        if entries.count != before {
            persist()
        }
    }

    package func remove(_ binding: AgentProcessBinding) {
        remove(owner: Owner(binding))
    }

    private func persist() {
        entries = Array(entries.sorted { $0.updatedAt > $1.updatedAt }.prefix(128))
        do { try preferences.setData(JSONEncoder().encode(entries), Self.key) }
        catch { logger.error("Could not encode approval recovery: \(error)") }
    }
}
