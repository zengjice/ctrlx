import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

package struct ChatIndexRequest: Equatable, Sendable {
    package var before: UUID?
    package var detail: UUID?
    /// Only the Host can supply a prompt from its verified message ledger.
    package var prompt: String?
    /// A local receipt can change a displayed row without appending to the source.
    package var ledgerRevision: UUID?

    package init(before: UUID? = nil, detail: UUID? = nil, prompt: String? = nil, ledgerRevision: UUID? = nil) {
        self.before = before
        self.detail = detail
        self.prompt = prompt
        self.ledgerRevision = ledgerRevision
    }
}

package struct ChatIndexPage: Sendable {
    package var messages: [RichChatMessage] = []
    package var inputDates: [UUID: Date] = [:]
    package var hasEarlier = false
    package var syncing = false
    package var issue: String?
    package var generation: UUID?
    package var revision: UUID?
    package var invalidAnchor = false
    package var pageID: UUID?
    package var unchanged = false
    package var independentOfOlderRecords = false

    package init(
        messages: [RichChatMessage] = [],
        inputDates: [UUID: Date] = [:],
        hasEarlier: Bool = false,
        syncing: Bool = false,
        issue: String? = nil,
        generation: UUID? = nil,
        revision: UUID? = nil,
        invalidAnchor: Bool = false,
        pageID: UUID? = nil,
        unchanged: Bool = false,
        independentOfOlderRecords: Bool = false
    ) {
        self.messages = messages
        self.inputDates = inputDates
        self.hasEarlier = hasEarlier
        self.syncing = syncing
        self.issue = issue
        self.generation = generation
        self.revision = revision
        self.invalidAnchor = invalidAnchor
        self.pageID = pageID
        self.unchanged = unchanged
        self.independentOfOlderRecords = independentOfOlderRecords
    }

    package mutating func omitIfKnown(_ known: UUID?) -> Bool {
        guard let known, known == pageID else { return false }
        messages = []
        unchanged = true
        return true
    }
}

extension AgentChatDatabase {
    package func page(
        _ request: ChatIndexRequest,
        file: ChatLogFile,
        source: AgentChatSource,
        progress: ChatIndexProgress,
        instance: AgentWorkflowInstance,
        completion: PluginWorkflowTurn?,
        appending: Bool,
        allowsBackfill: Bool
    ) throws -> ChatIndexPage {
        var page = ChatIndexPage(generation: progress.generation, revision: progress.revision)
        var end = progress.main.next
        var start: Int64?
        if let id = request.before ?? request.detail {
            var position = try number("SELECT pos FROM events WHERE message=?", [.text(id.uuidString)])
            if position == nil, let prompt = request.prompt {
                let digest = Value.blob(Self.digest(prompt))
                position = try number("SELECT pos FROM events WHERE prompt=? ORDER BY pos DESC LIMIT 1", [digest])
                if position == nil, progress.full != nil {
                    // A truncated input can acquire its ledger ID only after
                    // restoring the complete prompt from its matching step.
                    position = try number("""
                    SELECT e.pos FROM events e JOIN recovery r ON r.step=e.step
                    WHERE e.damaged=1 AND e.message IS NOT NULL AND r.prompt=?
                    ORDER BY e.pos DESC LIMIT 1
                    """, [digest])
                }
            }
            guard let position else {
                page.invalidAnchor = true
                page.issue = "This history position is no longer available. Return to the latest messages."
                return page
            }
            if request.detail != nil {
                start = position
                end = try number("SELECT pos FROM events WHERE message IS NOT NULL AND pos>? ORDER BY pos LIMIT 1", [.integer(position)]) ?? end
            } else {
                end = position
            }
        }
        if start == nil {
            var inputs: [Int64] = []
            try run(
                "SELECT pos FROM events WHERE message IS NOT NULL AND pos<? ORDER BY pos DESC LIMIT ?",
                [.integer(end), .integer(Int64(AgentChatWire.pageSize + 1))]
            ) { inputs.append($0.integer(0)) }
            if inputs.count > AgentChatWire.pageSize {
                inputs.removeLast()
                page.independentOfOlderRecords = true
                page.hasEarlier = true
            }
            start = inputs.last
            page.hasEarlier = page.hasEarlier || (allowsBackfill && progress.main.low > 0 && start != nil)
            page.syncing = appending || (allowsBackfill && (!progress.main.seeded || (inputs.count < AgentChatWire.pageSize && progress.main.low > 0)))
        }
        if temporary {
            page.issue = "Local chat cache unavailable. Only recent messages are available."
        } else if !allowsBackfill, progress.main.low > 0 {
            page.issue = "Local chat cache is full. Earlier history is paused."
        }
        if progress.main.low == 0, progress.ancestor != nil || progress.rollback > 0 {
            page.issue = "An earlier part of this conversation could not be verified."
        }
        guard let start else {
            if !page.syncing, try number("SELECT pos FROM events WHERE damaged=1 LIMIT 1") != nil {
                page.issue = AgentChatSourceError.malformed.localizedDescription
            }
            return page
        }

        var full: ChatLogFile?
        if
            let path = source.fullPath, let cursor = progress.full, let candidate = try? ChatLogFile(path: path, root: source.root),
            cursor.stamp.permits(candidate.stamp) {
            full = candidate
        }
        var turn: String?
        try run("SELECT turn FROM events WHERE turn IS NOT NULL AND pos<? ORDER BY pos DESC LIMIT 1", [.integer(start)]) { turn = $0.text(0) }
        if completion != nil, turn == nil {
            page.independentOfOlderRecords = false
        }
        var builder: ChatMessageBuilder?
        var blocked = false
        var retained = 0
        func consume(_ record: AgentChatRecord, at offset: Int64) {
            guard let builder, !blocked else { return }
            let previous = builder.byteCount
            builder.consume(record, offset: offset)
            retained += builder.byteCount - previous
            if retained > 16 * 1_024 * 1_024 {
                page.issue = "Some activity is too large for this page. Open the terminal for details."
                blocked = true
            }
        }

        let decoder = JSONDecoder()
        try run("SELECT pos,end,message,digest,body,step,damaged FROM events WHERE pos>=? AND pos<=? ORDER BY pos", [.integer(start), .integer(end)]) { row in
            try Task.checkCancellation()
            let boundary = row.integer(0) == end
            if boundary, blocked || builder?.hasPendingCommand != true {
                return
            }
            guard !blocked || row.text(2) != nil else { return }
            guard row.integer(0) >= 0, row.integer(0) <= row.integer(1), row.integer(1) <= file.stamp.size else {
                throw AgentChatSourceError.identity
            }
            let range = row.integer(0)..<row.integer(1)
            guard try file.signature(range) == row.data(3) else { throw AgentChatSourceError.identity }
            var record: AgentChatRecord
            if let data = row.data(4) {
                record = try decoder.decode(AgentChatRecord.self, from: data)
                if !blocked, let builder, builder.needsResult(record) {
                    guard let value = try file.project(range, source: source) else { throw AgentChatSourceError.identity }
                    record = value
                }
            } else {
                guard let value = try file.project(range, source: source) else { throw AgentChatSourceError.identity }
                record = value
            }
            // A Claude input can also finish calls from the previous turn.
            // Only ID-linked results belong on this side of the page boundary.
            if record.input != nil, !record.barrier, !record.parts.isEmpty {
                var prior = AgentChatRecord()
                record.parts.removeAll { part in
                    guard case .result(_?, _, _, _) = part else { return false }
                    prior.parts.append(part)
                    return true
                }
                consume(prior, at: range.lowerBound)
            }
            if boundary {
                return
            }
            if row.integer(6) != 0, let key = row.text(5), let full {
                try run("SELECT pos,end,digest FROM recovery WHERE step=?", [.text(key)]) { match in
                    guard match.integer(0) >= 0, match.integer(0) <= match.integer(1), match.integer(1) <= full.stamp.size else {
                        throw AgentChatSourceError.identity
                    }
                    let interval = match.integer(0)..<match.integer(1)
                    guard
                        try full.signature(interval) == match.data(2),
                        let restored = try full.project(interval, source: source), restored.stepKey == key, !restored.truncated,
                        restored.nativeID == record.nativeID else { return }
                    record = restored
                }
            }
            if record.truncated {
                page.issue = AgentChatSourceError.malformed.localizedDescription
            }
            if record.barrier {
                blocked = true
                turn = nil
                return
            }
            turn = record.turnID ?? turn
            if let input = record.input, let id = row.text(2).flatMap(UUID.init(uuidString:)) {
                if let builder {
                    page.messages.append(builder.message(instance: instance, completion: completion, latest: false))
                }
                blocked = false
                page.inputDates[id] = record.inputDate
                builder = ChatMessageBuilder(id: id, input: input, turn: turn)
            }
            consume(record, at: range.lowerBound)
        }
        if let builder {
            page.messages.append(builder.message(instance: instance, completion: completion, latest: end == progress.main.next && !blocked))
        }
        try full?.checkPath()
        return page
    }
}

/// Tool results are linked within a single public turn. Never display a
/// result just because it was adjacent to a call in the native log.
final private class ChatMessageBuilder {
    private struct Tool {
        package let id: String
        package let name: String
        package let command: String?
    }

    package let id: UUID
    package let input: String
    private let turn: String?
    private var answer = AgentChatHistory.Answer()
    private var issue: String?
    private var tools: [Tool] = []
    private var activity: [String: String] = [:]
    private var order: [String] = []
    package private(set) var byteCount = 0

    package init(id: UUID, input: String, turn: String?) {
        self.id = id
        self.input = input
        self.turn = turn
    }

    private func add(_ id: String, _ text: String) {
        if let previous = activity[id] {
            byteCount -= previous.utf8.count
        } else {
            order.append(id)
        }
        activity[id] = text
        byteCount += text.utf8.count
    }

    private func matchingTool(id: String?, name: String?) -> Int? {
        tools.firstIndex { tool in
            if let id {
                return tool.id == id
            }
            if let name {
                return tool.name == name
            }
            return true
        }
    }

    package var hasPendingCommand: Bool {
        tools.contains { $0.command != nil }
    }

    package func needsResult(_ record: AgentChatRecord) -> Bool {
        record.parts.contains { part in
            guard case let .result(id, name, _, _) = part, let index = matchingTool(id: id, name: name) else { return false }
            return tools[index].command != nil
        }
    }

    package func consume(_ record: AgentChatRecord, offset: Int64) {
        if record.startsBatch {
            tools.removeAll()
        }
        // Multiple text blocks in the same native record belong to one reply.
        var startsMessage = true
        for (index, part) in record.parts.enumerated() {
            switch part {
            case let .reply(text):
                answer.append(text, startsMessage: startsMessage)
                startsMessage = false
                byteCount += text.utf8.count
            case let .issue(text): issue = text
            case .compacted:
                add("compact-\(offset)", "Agent compacted the context.")
            case let .activity(id, text):
                tools.removeAll { $0.id == id }
                add(id, text)
            case let .call(native, name, command, path):
                let id = native ?? "tool-\(offset)-\(index)"
                guard activity[id] == nil else { continue }
                tools.append(.init(id: id, name: name, command: command))
                if let command {
                    add(id, AgentHandoffItem.commandExecutionText(command: command, exitCode: nil, output: nil))
                }
                if let path {
                    add(id, AgentHandoffItem.fileChangeText(paths: [path]))
                }
            case let .result(id, name, exit, text):
                guard let index = matchingTool(id: id, name: name) else { continue }
                let tool = tools.remove(at: index)
                if let command = tool.command {
                    add(tool.id, AgentHandoffItem.commandExecutionText(command: command, exitCode: exit, output: text))
                }
            }
        }
    }

    package func message(instance: AgentWorkflowInstance, completion: PluginWorkflowTurn?, latest: Bool) -> RichChatMessage {
        .init(
            id: id,
            text: input,
            answer: answer.text.isEmpty ? nil : answer.text,
            answerSegmentStarts: answer.segmentStarts,
            activity: order.compactMap { activity[$0] },
            pending: latest && (instance.readiness == .busy || instance.readiness == .awaitingHuman),
            issue: issue,
            actions: answer.text.isEmpty ? [] : [.init(id: "copy", title: "Copy Reply")],
            activityIDs: order,
            source: .init(instance),
            completionTurn: completion.flatMap { $0.nativeTurnID == turn ? $0 : nil }
        )
    }
}
