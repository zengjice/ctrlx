import CtrlxServerCore
import CryptoKit
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Darwin
import Foundation

/// The export is the verified native history, before handoff budgeting or
/// rendering. Keep only a few open conversations and skip unchanged files.
package actor AgentChatHistory {
    package init() { }

    private struct Key: Hashable {
        package let host: UUID
        package let pane: UUID
        package let plugin: String
        package let conversation: String
        package let runtime: String
        package let directory: String

        package init(_ instance: AgentWorkflowInstance) {
            self.host = instance.hostID
            self.pane = instance.workspacePane.paneID
            self.plugin = instance.pluginID
            self.conversation = instance.conversationID
            self.runtime = instance.processRuntimeID
            self.directory = instance.workingDirectory
        }
    }

    private struct Stamp: Equatable {
        package let size: UInt64
        package let modified: Date?

        package init(path: String) throws {
            var value = stat()
            guard lstat(path, &value) == 0, (value.st_mode & S_IFMT) == S_IFREG else {
                throw AgentWorkflowError("Could not inspect the native conversation history.")
            }
            self.size = UInt64(max(0, value.st_size))
            // Match the JSONL reader's epoch conversion. Foundation attributes
            // can round the same nanosecond timestamp to a different Date.
            self.modified = Date(timeIntervalSince1970: TimeInterval(value.st_mtimespec.tv_sec) + TimeInterval(value.st_mtimespec.tv_nsec) / 1_000_000_000)
        }

        package init(evidence: AgentHandoffFileEvidence) {
            self.size = evidence.byteCount
            self.modified = evidence.modifiedAt
        }
    }

    private struct Cache {
        package let export: AgentHandoffExport
        package let stamp: Stamp
        package var checked: ContinuousClock.Instant
        package var used: ContinuousClock.Instant
        package var presentation: Presentation?
    }

    package struct Snapshot: Sendable {
        package struct MessageBinding: Sendable {
            package let index: Int
            package let id: UUID
        }

        package let messages: [RichChatMessage]
        package let bindings: [MessageBinding]
        package let inputDates: [UUID: Date]
        package let omittedAtSource: Int
    }

    private struct Presentation {
        package let readiness: AgentWorkflowReadiness
        package let completion: PluginWorkflowTurn?
        package let snapshot: Snapshot
    }

    private struct Read {
        package let id = UUID()
        package let task: Task<AgentHandoffExport, Error>
    }

    private var cache: [Key: Cache] = [:]
    private var reads: [Key: Read] = [:]

    package func items(for instance: AgentWorkflowInstance, load: @escaping @Sendable () async throws -> AgentHandoffExport) async throws -> AgentHandoffExport {
        let key = Key(instance)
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
        let work: Read
        if let existing = reads[key] {
            work = existing
        } else {
            work = Read(task: Task { try await load() })
            reads[key] = work
        }
        defer {
            if reads[key]?.id == work.id {
                reads[key] = nil
            }
        }
        let exported = try await work.task.value
        guard exported.pluginID == instance.pluginID, exported.conversationID.caseInsensitiveCompare(instance.conversationID) == .orderedSame else {
            throw AgentWorkflowError("The native history belongs to another Agent conversation.")
        }
        // A live append after export must invalidate this cache on the next scan.
        if reads[key]?.id == work.id {
            let stamp = Stamp(evidence: exported.evidence)
            cache[key] = .init(export: exported, stamp: stamp, checked: .now, used: .now)
        }
        while cache.count > 3, let oldest = cache.min(by: { $0.value.used < $1.value.used })?.key {
            cache[oldest] = nil
        }
        return exported
    }

    package func snapshot(for instance: AgentWorkflowInstance, completion: PluginWorkflowTurn?, load: @escaping @Sendable () async throws -> AgentHandoffExport) async throws -> Snapshot {
        let exported = try await items(for: instance, load: load)
        try Task.checkCancellation()
        let key = Key(instance)
        let completion = completion?.transcriptPath == exported.evidence.path ? completion : nil
        if
            let saved = cache[key], saved.export.evidence == exported.evidence,
            let presentation = saved.presentation, presentation.readiness == instance.readiness, presentation.completion == completion {
            return presentation.snapshot
        }
        // This runs on the history actor, never the AppCoordinator's main actor.
        let messages = Self.messages(exported.items, instance: instance, completion: completion)
        let bindings = Self.bindings(in: messages)
        var dates: [UUID: Date] = [:]
        for item in exported.items where item.kind == .userMessage {
            if let date = item.timestamp {
                dates[Self.identifier(item.id, instance: instance)] = date
            }
        }
        let snapshot = Snapshot(messages: messages, bindings: bindings, inputDates: dates, omittedAtSource: exported.omittedAtSource)
        if cache[key]?.export.evidence == exported.evidence {
            cache[key]?.presentation = .init(readiness: instance.readiness, completion: completion, snapshot: snapshot)
        }
        return snapshot
    }

    package static func bindings(in messages: [RichChatMessage]) -> [Snapshot.MessageBinding] {
        messages.enumerated().compactMap { index, row in
            guard let id = AgentMessage.promptID(in: row.text) else { return nil }
            return .init(index: index, id: id)
        }
    }

    package static func identifier(_ nativeID: String, instance: AgentWorkflowInstance) -> UUID {
        let digest = SHA256.hash(data: Data("\(instance.hostID):\(instance.pluginID):\(instance.conversationID):\(nativeID)".utf8))
        let bytes = Array(digest.prefix(16))
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    package struct Answer {
        package private(set) var text = ""
        private var utf16Count = 0
        private var starts: [Int] = []

        package var segmentStarts: [Int]? {
            starts.isEmpty ? nil : starts
        }

        package mutating func append(_ part: String, startsMessage: Bool = true) {
            if !text.isEmpty {
                text += "\n\n"
                utf16Count += 2
                // Bound the extra metadata sent with a preview. Overflow stays in the last bubble.
                if startsMessage, !part.isEmpty, starts.count < 256 {
                    starts.append(utf16Count)
                }
            }
            text += part
            utf16Count += part.utf16.count
        }
    }

    package static func answerSegments(_ answer: String, starts: [Int]?) -> [String] {
        guard let starts, !starts.isEmpty else { return [answer] }
        let utf16 = answer.utf16
        let total = utf16.count
        var parts: [String] = []
        var start = 0
        for next in starts {
            if next >= total {
                break
            }
            guard
                next > start + 2,
                let sepStart = utf16.index(utf16.startIndex, offsetBy: next - 2, limitedBy: utf16.endIndex),
                let sepEnd = utf16.index(utf16.startIndex, offsetBy: next, limitedBy: utf16.endIndex),
                let partStart = utf16.index(utf16.startIndex, offsetBy: start, limitedBy: utf16.endIndex),
                String(decoding: utf16[sepStart..<sepEnd], as: UTF16.self) == "\n\n" else {
                return [answer]
            }
            parts.append(String(decoding: utf16[partStart..<sepStart], as: UTF16.self))
            start = next
        }
        if let tailStart = utf16.index(utf16.startIndex, offsetBy: start, limitedBy: utf16.endIndex) {
            parts.append(String(decoding: utf16[tailStart..<utf16.endIndex], as: UTF16.self))
        }
        return parts
    }

    package static func transformAnswer(_ answer: String, starts: [Int]?, transform: (String) -> String) -> (text: String, segmentStarts: [Int]?) {
        guard let starts, !starts.isEmpty else {
            return (transform(answer), nil)
        }
        let segments = answerSegments(answer, starts: starts)
        var rebuilt = Answer()
        for segment in segments {
            let value = transform(segment)
            if !value.isEmpty {
                rebuilt.append(value)
            }
        }
        return (rebuilt.text, rebuilt.segmentStarts)
    }

    package static func messages(_ items: [AgentHandoffItem], instance: AgentWorkflowInstance, completion: PluginWorkflowTurn? = nil) -> [RichChatMessage] {
        struct Row {
            let id: UUID
            var input = ""
            var answer = Answer()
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
                rows[index].answer.append("[Native compacted context]\n" + item.text)
            case .assistantMessage:
                rows[index].answer.append(item.text)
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
            return .init(
                id: row.id, text: row.input,
                answer: row.answer.text.isEmpty ? nil : row.answer.text, answerSegmentStarts: row.answer.segmentStarts,
                activity: row.activity, pending: pending, issue: row.issue,
                actions: row.answer.text.isEmpty ? [] : [.init(id: "copy", title: "Copy Reply")],
                activityIDs: row.activityIDs, source: .init(instance),
                completionTurn: completion.flatMap { row.turns.contains($0.nativeTurnID) ? $0 : nil }
            )
        }
    }

    package static func bounded(_ messages: [RichChatMessage]) -> (messages: [RichChatMessage], references: [AgentChatTextReference]) {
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
            return RichChatMessage(
                id: message.id, text: input, answer: answer, answerSegmentStarts: message.answerSegmentStarts,
                activity: activity, pending: message.pending, issue: issue, actions: actions, activityIDs: ids,
                source: message.source, completionTurn: message.completionTurn, recovery: message.recovery,
                delegationReports: message.delegationReports, isVerifiedBotReply: message.isVerifiedBotReply
            )
        }
        return (result, references)
    }

    package static func text(_ reference: AgentChatTextReference, offset: Int, messages: [RichChatMessage]) throws -> AgentChatTextPage {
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

    package static func prefix(_ value: String, bytes: Int) -> String {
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
