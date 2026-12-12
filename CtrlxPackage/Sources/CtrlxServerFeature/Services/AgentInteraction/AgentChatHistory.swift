import CryptoKit
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// The export is the verified native history, before handoff budgeting or
/// rendering. Keep only a few open conversations and skip unchanged files.
actor AgentChatHistory {
    private struct Key: Hashable {
        let host: UUID
        let pane: UUID
        let plugin: String
        let conversation: String
        let runtime: String
        let directory: String
    }

    private struct Stamp: Equatable {
        let size: UInt64
        let modified: Date?

        init(path: String) throws {
            let values = try FileManager.default.attributesOfItem(atPath: path)
            self.size = (values[.size] as? NSNumber)?.uint64Value ?? 0
            self.modified = values[.modificationDate] as? Date
        }

        init(evidence: AgentHandoffFileEvidence) {
            self.size = evidence.byteCount
            self.modified = evidence.modifiedAt
        }
    }

    private struct Cache {
        let export: AgentHandoffExport
        let stamp: Stamp
        var checked: ContinuousClock.Instant
        var used: ContinuousClock.Instant
    }

    private var cache: [Key: Cache] = [:]
    private var reads: [Key: Task<AgentHandoffExport, Error>] = [:]

    func items(for instance: AgentWorkflowInstance, load: @escaping @Sendable () async throws -> AgentHandoffExport) async throws -> AgentHandoffExport {
        let key = Key(host: instance.hostID, pane: instance.workspacePane.paneID, plugin: instance.pluginID, conversation: instance.conversationID, runtime: instance.processRuntimeID, directory: instance.workingDirectory)
        if var saved = cache[key] {
            let now = ContinuousClock.now
            if now - saved.checked < .seconds(1) {
                saved.used = now
                cache[key] = saved
                return saved.export
            }
            if (try? Stamp(path: saved.export.evidence.path)) == saved.stamp {
                saved.checked = now
                saved.used = now
                cache[key] = saved
                return saved.export
            }
        }
        let work: Task<AgentHandoffExport, Error>
        if let existing = reads[key] {
            work = existing
        } else {
            work = Task { try await load() }
            reads[key] = work
        }
        defer { reads[key] = nil }
        let exported = try await work.value
        guard exported.pluginID == instance.pluginID, exported.conversationID.caseInsensitiveCompare(instance.conversationID) == .orderedSame else {
            throw AgentWorkflowError("The native history belongs to another Agent conversation.")
        }
        // A live append after export must invalidate this cache on the next scan.
        let stamp = Stamp(evidence: exported.evidence)
        cache[key] = .init(export: exported, stamp: stamp, checked: .now, used: .now)
        while cache.count > 3, let oldest = cache.min(by: { $0.value.used < $1.value.used })?.key {
            cache[oldest] = nil
        }
        return exported
    }

    static func identifier(_ nativeID: String, instance: AgentWorkflowInstance) -> UUID {
        let digest = SHA256.hash(data: Data("\(instance.hostID):\(instance.pluginID):\(instance.conversationID):\(nativeID)".utf8))
        let bytes = Array(digest.prefix(16))
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    static func messages(_ items: [AgentHandoffItem], instance: AgentWorkflowInstance, completion: PluginWorkflowTurn? = nil) -> [RichChatMessage] {
        struct Row {
            let id: UUID
            var input = ""
            var answer = ""
            var activity: [String] = []
            var activityIDs: [String] = []
            var issue: String?
            var turns: Set<String> = []
        }
        var rows: [Row] = []
        for item in items {
            if item.kind == .userMessage {
                rows.append(.init(id: identifier(item.id, instance: instance), input: item.text, turns: Set([item.nativeTurnID].compactMap { $0 })))
                continue
            }
            if rows.isEmpty {
                rows.append(.init(id: identifier(item.id, instance: instance)))
            }
            let index = rows.count - 1
            if let turn = item.nativeTurnID {
                rows[index].turns.insert(turn)
            }
            switch item.kind {
            case .summary:
                rows[index].answer += (rows[index].answer.isEmpty ? "" : "\n\n") + "[Native compacted context]\n" + item.text
            case .assistantMessage:
                rows[index].answer += (rows[index].answer.isEmpty ? "" : "\n\n") + item.text
            case .commandExecution,
                 .fileChange,
                 .proposedPlan:
                if !rows[index].activityIDs.contains(item.id) {
                    rows[index].activityIDs.append(item.id)
                    rows[index].activity.append(item.text)
                }
            case .error,
                 .interrupted:
                rows[index].issue = item.text
            case .userMessage: break
            }
        }
        return rows.enumerated().map { index, row in
            let pending = index == rows.count - 1 && (instance.readiness == .busy || instance.readiness == .awaitingHuman)
            return .init(id: row.id, text: row.input, answer: row.answer.isEmpty ? nil : row.answer, activity: row.activity, pending: pending, issue: row.issue, actions: row.answer.isEmpty ? [] : [.init(id: "copy", title: "Copy Reply")], activityIDs: row.activityIDs, source: .init(instance), completionTurn: completion.flatMap { row.turns.contains($0.nativeTurnID) ? $0 : nil })
        }
    }

    static func bounded(_ messages: [RichChatMessage]) -> (messages: [RichChatMessage], references: [AgentChatTextReference]) {
        var references: [AgentChatTextReference] = []
        let result = messages.map { message in
            func preview(_ value: String, part: AgentChatTextPart, activityID: String? = nil, bytes: Int = AgentChatWire.previewBytes) -> String {
                guard value.utf8.count > bytes else { return value }
                references.append(.init(messageID: message.id, part: part, byteCount: value.utf8.count, sha256: digest(value), activityID: activityID))
                return prefix(value, bytes: bytes)
            }
            let input = preview(message.text, part: .input)
            let answer = message.answer.map { preview($0, part: .answer) }
            // Large activity logs remain accessible through the same bounded text API.
            var ids = Array((message.activityIDs ?? message.activity.indices.map(String.init)).prefix(18))
            var activity = message.activity.prefix(18).enumerated().map { index, text in
                preview(text, part: .activity, activityID: ids[index], bytes: 384)
            }
            if message.activity.count > 18 {
                let text = message.activity.dropFirst(18).joined(separator: "\n\n")
                references.append(.init(messageID: message.id, part: .activity, byteCount: text.utf8.count, sha256: digest(text), activityID: "__remaining__"))
                ids.append("__remaining__")
                activity.append("More native activity (\(message.activity.count - 18) entries)")
            }
            let issue = message.issue.map { preview($0, part: .issue) }
            var actions = message.actions
            if references.contains(where: { $0.messageID == message.id }) {
                actions.append(.init(id: "load-text", title: "Load Complete Text"))
            }
            return RichChatMessage(id: message.id, text: input, answer: answer, activity: activity, pending: message.pending, issue: issue, actions: actions, activityIDs: ids, source: message.source, completionTurn: message.completionTurn, recovery: message.recovery)
        }
        return (result, references)
    }

    static func text(_ reference: AgentChatTextReference, offset: Int, messages: [RichChatMessage]) throws -> AgentChatTextPage {
        guard let message = messages.first(where: { $0.id == reference.messageID }) else {
            throw AgentWorkflowError("The message is no longer in this native history. Refresh the conversation.")
        }
        let value: String
        switch reference.part {
        case .input: value = message.text
        case .answer: value = message.answer ?? ""
        case .issue: value = message.issue ?? ""
        case .activity:
            if reference.activityID == "__remaining__" {
                value = message.activity.dropFirst(18).joined(separator: "\n\n")
                break
            }
            guard let id = reference.activityID, let index = message.activityIDs?.firstIndex(of: id), message.activity.indices.contains(index) else {
                throw AgentWorkflowError("The native activity changed. Refresh the conversation.")
            }
            value = message.activity[index]
        }
        let bytes = Data(value.utf8)
        guard reference.byteCount == bytes.count, reference.sha256 == digest(value), offset >= 0, offset <= bytes.count else {
            throw AgentWorkflowError("The native text changed. Refresh before loading it again.")
        }
        guard let remaining = String(data: bytes.dropFirst(offset), encoding: .utf8) else {
            throw AgentWorkflowError("The text offset is not a UTF-8 boundary.")
        }
        let chunk = prefix(remaining, bytes: AgentChatWire.textChunkBytes)
        let end = offset + chunk.utf8.count
        return .init(reference: reference, offset: offset, text: chunk, nextOffset: end < bytes.count ? end : nil)
    }

    static func prefix(_ value: String, bytes: Int) -> String {
        var data = Data(value.utf8.prefix(bytes))
        while !data.isEmpty {
            if let string = String(data: data, encoding: .utf8) {
                return string
            }
            data.removeLast()
        }
        return ""
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
