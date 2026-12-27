import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import Foundation

/// Exports a verified Claude Code native JSONL session into normalized
/// `AgentHandoffItem` records.
///
/// Reconstructs the active `parentUuid` branch without retaining raw JSON dicts
/// in RAM, drops sidechains, thinking traces, internal meta frames, and raw
/// binary payloads, unwraps `<pasted_content>` workflow envelopes, and respects
/// native compaction boundaries (`compact_boundary` / `isCompactSummary`).
public enum ClaudeContextExporter {
    private static let stopFeedbackPrefix = "Stop hook feedback:"
    private static let fileEditTools: Set = ["Edit", "Write", "MultiEdit", "NotebookEdit"]

    private struct ToolUse: Sendable {
        let id: String
        let name: String
        let command: String?
        let filePath: String?
        let planText: String?
    }

    private struct ToolResult: Sendable {
        let toolUseID: String
        let isError: Bool
        let output: String?

        /// Successful commands can print "exit code: 1" in logs or diffs.
        var exitCode: Int {
            isError ? (ClaudeContextExporter.parseExitCode(in: output) ?? 1) : 0
        }
    }

    private enum Payload: Sendable {
        case summary(String)
        case user(text: String?, toolResults: [ToolResult])
        case assistant(messageID: String?, texts: [String], toolUses: [ToolUse])
        case systemError(String)
        case structural
    }

    private struct CompactRecord: Sendable {
        let lineNumber: Int
        let uuid: String?
        let parentUUID: String?
        let logicalParentUUID: String?
        let type: String
        let subtype: String?
        let isCompactSummary: Bool
        let isMeta: Bool
        let isApiErrorMessage: Bool
        let promptID: String?
        let timestamp: Date?
        let payload: Payload
        var contextUsage: AgentContextUsage? = nil
        var contextBytes = 0
    }

    private struct PendingToolUse: Sendable {
        let use: ToolUse
        let timestamp: Date?
        let turnID: String?
        let lineNumber: Int
    }

    private struct EmittedItem: Sendable {
        let lineNumber: Int
        let order: Int
        let item: AgentHandoffItem
    }

    public static func export(
        sessionID: String,
        filePath: String,
        afterCursor: String? = nil,
        budget: AgentHandoffExportBudget = .init()
    ) throws -> AgentHandoffExport {
        guard let parsedUUID = UUID(uuidString: sessionID) else {
            throw AgentHandoffExportError("Invalid Claude Code conversation ID.")
        }
        let normalizedSessionID = parsedUUID.uuidString.lowercased()
        let minLine = try parseLineCursor(afterCursor)
        var records: [CompactRecord] = []
        var sawSessionMatch = false
        var malformedLines = 0
        var unrecoveredOversizedLines = 0

        func validateRetainedState() throws {
            var retained = budget
            try retained.addRecords(records.count)
            for record in records {
                try retained.add(record.uuid)
                try retained.add(record.parentUUID)
                try retained.add(record.logicalParentUUID)
                try retained.add(record.type)
                try retained.add(record.subtype)
                try retained.add(record.promptID)
                try retained.add(record.contextUsage?.model)
                switch record.payload {
                case let .summary(text),
                     let .systemError(text):
                    try retained.add(text)
                case let .user(text, toolResults):
                    try retained.add(text)
                    try retained.addRecords(toolResults.count)
                    for result in toolResults {
                        try retained.add(result.toolUseID)
                        try retained.add(result.output)
                    }
                case let .assistant(messageID, texts, toolUses):
                    try retained.add(messageID)
                    try retained.addRecords(texts.count + toolUses.count)
                    for text in texts {
                        try retained.add(text)
                    }
                    for use in toolUses {
                        try retained.add(use.id)
                        try retained.add(use.name)
                        try retained.add(use.command)
                        try retained.add(use.filePath)
                        try retained.add(use.planText)
                    }
                case .structural:
                    break
                }
            }
        }

        let readResult = try AgentHandoffJSONLReader.read(
            path: filePath,
            onOversizedLine: { lineNumber, fields in
                guard let fields else {
                    unrecoveredOversizedLines += 1
                    return
                }
                guard let type = fields["type"] else { return }
                if let recordSessionID = fields["sessionId"] {
                    guard recordSessionID.lowercased() == normalizedSessionID else { return }
                    sawSessionMatch = true
                } else if type != "summary" {
                    return
                }
                if fields["isSidechain"] == "true" {
                    return
                }
                guard let uuid = fields["uuid"], !uuid.isEmpty else {
                    if type == "user" || type == "assistant" || type == "system" {
                        unrecoveredOversizedLines += 1
                    }
                    return
                }
                records.append(CompactRecord(
                    lineNumber: lineNumber,
                    uuid: uuid,
                    parentUUID: fields["parentUuid"],
                    logicalParentUUID: fields["logicalParentUuid"],
                    type: type,
                    subtype: fields["subtype"],
                    isCompactSummary: fields["isCompactSummary"] == "true",
                    isMeta: false,
                    isApiErrorMessage: false,
                    promptID: fields["promptId"],
                    timestamp: AgentTurnActivity.parseTimestamp(fields["timestamp"]),
                    payload: .structural,
                    contextBytes: Int.max
                ))
            },
            validateRetainedState: validateRetainedState
        ) { lineNumber, lineData in
            guard let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                malformedLines += 1
                return
            }
            guard let type = json["type"] as? String else { return }
            if let recordSessionID = json["sessionId"] as? String {
                guard recordSessionID.lowercased() == normalizedSessionID else { return }
                sawSessionMatch = true
            } else if type != "summary" {
                return
            }
            if json["isSidechain"] as? Bool == true {
                return
            }

            let subtype = json["subtype"] as? String
            let isCompactSummary = json["isCompactSummary"] as? Bool == true
            let isMeta = json["isMeta"] as? Bool == true
            let isApiErrorMessage = json["isApiErrorMessage"] as? Bool == true
            let preventContinuation = json["preventContinuation"] as? Bool == true
            let payload = compactPayload(
                type: type,
                subtype: subtype,
                isMeta: isMeta,
                isCompactSummary: isCompactSummary,
                preventContinuation: preventContinuation,
                json: json
            )

            // Keep lightweight structural links (uuid/parentUuid only) so chains
            // spanning progress/system rows never break while RAM stays bounded.
            let uuid = json["uuid"] as? String
            if case .structural = payload, uuid == nil {
                return
            }
            records.append(CompactRecord(
                lineNumber: lineNumber,
                uuid: uuid,
                parentUUID: json["parentUuid"] as? String,
                logicalParentUUID: json["logicalParentUuid"] as? String,
                type: type,
                subtype: subtype,
                isCompactSummary: isCompactSummary,
                isMeta: isMeta,
                isApiErrorMessage: isApiErrorMessage,
                promptID: json["promptId"] as? String,
                timestamp: AgentTurnActivity.parseTimestamp(json["timestamp"] as? String),
                payload: payload,
                contextUsage: Self.contextUsage(json),
                contextBytes: lineData.count
            ))
        }

        if readResult.totalLines > 0, !sawSessionMatch {
            throw AgentHandoffExportError("The Claude Code transcript does not belong to conversation \(sessionID).")
        }

        let unrecoverableDroppedLines = unrecoveredOversizedLines + malformedLines
        let branch = try selectActiveBranch(
            records,
            sessionID: sessionID,
            unrecoverableDroppedLines: unrecoverableDroppedLines
        )
        let items = extractItems(
            from: branch.records,
            sessionID: sessionID,
            minLine: minLine
        )
        var exportedBudget = budget
        for item in items {
            try exportedBudget.add(item)
        }
        var contextUsage: AgentContextUsage?
        if let index = branch.records.lastIndex(where: { $0.contextUsage != nil }), let usage = branch.records[index].contextUsage, var used = usage.usedTokens {
            let tail = branch.records.dropFirst(index + 1)
            for record in tail {
                used = used > Int.max - record.contextBytes ? Int.max : used + record.contextBytes
            }
            contextUsage = AgentContextUsage(model: usage.model, windowTokens: usage.windowTokens, usedTokens: used, usedTokensEstimated: !tail.isEmpty)
        }
        return AgentHandoffExport(
            pluginID: ClaudeCodePluginCore.pluginID,
            conversationID: sessionID,
            items: items,
            evidence: readResult.evidence,
            omittedAtSource: readResult.omittedOversizedLines + malformedLines + branch.omittedPreCompact,
            preCompactionUserDigests: branch.preCompactionUserDigests,
            contextUsage: contextUsage
        )
    }

    private static func contextUsage(_ json: [String: Any]) -> AgentContextUsage? {
        guard
            json["type"] as? String == "assistant", json["isMeta"] as? Bool != true,
            json["isApiErrorMessage"] as? Bool != true, json["preventContinuation"] as? Bool != true,
            let message = json["message"] as? [String: Any], let usage = message["usage"] as? [String: Any],
            message["model"] as? String != "<synthetic>",
            let input = usage["input_tokens"] as? Int, input >= 0 else { return nil }
        var total = input
        for key in ["cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens"] {
            let value = usage[key] as? Int ?? 0
            guard value >= 0, total <= Int.max - value else { return nil }
            total += value
        }
        return AgentContextUsage(model: message["model"] as? String, usedTokens: total)
    }

    private static func compactPayload(
        type: String,
        subtype: String?,
        isMeta: Bool,
        isCompactSummary: Bool,
        preventContinuation: Bool,
        json: [String: Any]
    ) -> Payload {
        switch type {
        case "summary":
            if let text = json["summary"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .summary(text)
            }
            return .structural

        case "user":
            if isCompactSummary {
                return .user(text: extractUserText(from: json, allowAttachmentPlaceholder: false), toolResults: [])
            }
            if isMeta {
                return .structural
            }
            let toolResults = extractToolResults(from: json)
            let userText = extractUserText(from: json, allowAttachmentPlaceholder: toolResults.isEmpty)
            if userText == nil, toolResults.isEmpty {
                return .structural
            }
            return .user(text: userText, toolResults: toolResults)

        case "assistant":
            guard let message = json["message"] as? [String: Any] else { return .structural }
            let messageID = message["id"] as? String
            let blocks = message["content"] as? [[String: Any]] ?? []
            var texts: [String] = []
            var toolUses: [ToolUse] = []
            for block in blocks {
                switch block["type"] as? String {
                case "text":
                    if let text = block["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        texts.append(text)
                    }
                case "tool_use":
                    guard let toolID = block["id"] as? String, let name = block["name"] as? String else { continue }
                    let input = block["input"] as? [String: Any] ?? [:]
                    if name == "Bash" {
                        toolUses.append(ToolUse(
                            id: toolID,
                            name: name,
                            command: input["command"] as? String,
                            filePath: nil,
                            planText: nil
                        ))
                    } else if fileEditTools.contains(name) {
                        let path = (input["file_path"] as? String) ?? (input["notebook_path"] as? String)
                        if let path, !path.isEmpty {
                            toolUses.append(ToolUse(
                                id: toolID,
                                name: name,
                                command: nil,
                                filePath: path,
                                planText: nil
                            ))
                        }
                    } else if name == "ExitPlanMode", let plan = input["plan"] as? String, !plan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        toolUses.append(ToolUse(
                            id: toolID,
                            name: name,
                            command: nil,
                            filePath: nil,
                            planText: plan
                        ))
                    }
                default:
                    // Deliberately exclude thinking, redacted_thinking, and binary blocks.
                    break
                }
            }
            if texts.isEmpty, toolUses.isEmpty {
                return .structural
            }
            return .assistant(messageID: messageID, texts: texts, toolUses: toolUses)

        case "system":
            if subtype == "api_error" || preventContinuation {
                let message = (json["content"] as? String)
                    ?? ((json["error"] as? [String: Any])?["message"] as? String)
                    ?? (json["error"] as? String)
                if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return .systemError(message)
                }
            }
            return .structural

        default:
            return .structural
        }
    }

    private struct ActiveBranchResult {
        let records: [CompactRecord]
        let omittedPreCompact: Int
        let preCompactionUserDigests: [AgentHandoffUserDigest]
    }

    /// Walks backward from the newest active conversation leaf through `parentUuid`
    /// so rewound/abandoned branches are excluded, stops at a native
    /// `compact_boundary` when a post-compaction summary is present downstream,
    /// and fails closed if an unrecoverable dropped line breaks the active chain.
    private static func selectActiveBranch(
        _ records: [CompactRecord],
        sessionID: String,
        unrecoverableDroppedLines: Int
    ) throws -> ActiveBranchResult {
        let byUUID = Dictionary(records.compactMap { r in r.uuid.map { ($0, r) } }, uniquingKeysWith: { _, latest in latest })
        // Prefer the newest user/assistant leaf so a disconnected trailing `system`
        // row cannot wipe out the conversation branch.
        guard
            let leaf = records.last(where: { $0.uuid != nil && ($0.type == "user" || $0.type == "assistant") })
            ?? records.last(where: { $0.uuid != nil && $0.type == "system" }) else {
            return ActiveBranchResult(records: records, omittedPreCompact: 0, preCompactionUserDigests: [])
        }

        var walked: [CompactRecord] = []
        var visited = Set<String>()
        var current: CompactRecord? = leaf
        var sawCompactSummaryDownstream = false
        var stoppedAtCompactBoundary = false
        var preCompactionUserDigests: [AgentHandoffUserDigest] = []

        while let record = current {
            if let uuid = record.uuid, !visited.insert(uuid).inserted {
                break
            }
            if record.type == "system", record.subtype == "compact_boundary", sawCompactSummaryDownstream {
                stoppedAtCompactBoundary = true
                // Continue walking verified pre-compaction ancestors solely to
                // collect user prompt digests for multi-hop verification.
                var ancestor = (record.parentUUID ?? record.logicalParentUUID).flatMap { byUUID[$0] }
                while let node = ancestor {
                    if let uuid = node.uuid, !visited.insert(uuid).inserted {
                        break
                    }
                    if
                        case let .user(text, _) = node.payload,
                        let text, !text.isEmpty,
                        !node.isCompactSummary, !node.isMeta {
                        let normalized = AgentHandoffBuilder.normalizedPromptForDigest(text)
                        preCompactionUserDigests.append(AgentHandoffUserDigest(
                            promptSHA256: AgentHandoffBuilder.sha256Hex(normalized),
                            nativeTurnID: node.promptID ?? node.uuid,
                            timestamp: node.timestamp,
                            sourcePluginID: ClaudeCodePluginCore.pluginID,
                            sourceConversationID: sessionID
                        ))
                    }
                    let nextAncestorID = node.parentUUID ?? node.logicalParentUUID
                    ancestor = nextAncestorID.flatMap { byUUID[$0] }
                }
                preCompactionUserDigests.reverse()
                break
            }
            walked.append(record)
            if record.isCompactSummary {
                sawCompactSummaryDownstream = true
            }
            let nextID = record.parentUUID ?? record.logicalParentUUID
            if let nextID, let parent = byUUID[nextID] {
                current = parent
            } else if nextID != nil, unrecoverableDroppedLines > 0 {
                // Never guess a previous record by line order — doing so could
                // splice an abandoned rewound branch into the active history.
                throw AgentHandoffExportError("The Claude Code transcript has a broken parent chain after an unreadable record and cannot be safely handed off.")
            } else {
                break
            }
        }
        walked.reverse()

        // Include trailing system errors emitted after the last user/assistant leaf.
        let walkedLines = Set(walked.map(\.lineNumber))
        let trailingErrors = records.filter { record in
            record.lineNumber > leaf.lineNumber
                && !walkedLines.contains(record.lineNumber)
                && {
                    if case .systemError = record.payload {
                        return true
                    }
                    return false
                }()
        }
        if !trailingErrors.isEmpty {
            walked.append(contentsOf: trailingErrors)
        }

        // Include standalone `summary` rows when no compact summary exists in the branch.
        if !sawCompactSummaryDownstream {
            let summaries = records.filter { $0.type == "summary" }
            if !summaries.isEmpty {
                let existingLines = Set(walked.map(\.lineNumber))
                let extra = summaries.filter { !existingLines.contains($0.lineNumber) }
                walked = (walked + extra).sorted { $0.lineNumber < $1.lineNumber }
            }
        }

        let omittedPreCompact = stoppedAtCompactBoundary
            ? max(
                0,
                records.filter { $0.type == "user" || $0.type == "assistant" }.count
                    - walked.filter { $0.type == "user" || $0.type == "assistant" }.count
            )
            : 0
        return ActiveBranchResult(
            records: walked,
            omittedPreCompact: omittedPreCompact,
            preCompactionUserDigests: preCompactionUserDigests
        )
    }

    private static func extractItems(
        from records: [CompactRecord],
        sessionID: String,
        minLine: Int
    ) -> [AgentHandoffItem] {
        var emitted: [EmittedItem] = []
        var nextOrder = 0
        var pendingTools: [String: PendingToolUse] = [:]
        var resolvedToolIDs = Set<String>()
        var currentTurnID: String?

        // Coalesce multi-line assistant chunks sharing the same `message.id`.
        var activeAssistantMessageID: String?
        var activeAssistantEmittedIndex: Int?
        var activeAssistantTexts: [String] = []

        func flushAssistant() {
            activeAssistantMessageID = nil
            activeAssistantEmittedIndex = nil
            activeAssistantTexts.removeAll(keepingCapacity: true)
        }

        func appendItem(
            lineNumber: Int,
            id: String,
            kind: AgentHandoffItem.Kind,
            role: AgentHandoffItem.Role,
            text: String,
            timestamp: Date?,
            turnID: String?,
            exitCode: Int? = nil,
            filePaths: [String]? = nil,
            status: String? = nil
        ) {
            guard lineNumber > minLine else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            nextOrder += 1
            emitted.append(EmittedItem(
                lineNumber: lineNumber,
                order: nextOrder,
                item: AgentHandoffItem(
                    id: id,
                    sequence: nextOrder,
                    kind: kind,
                    role: role,
                    text: trimmed,
                    timestamp: timestamp,
                    nativeTurnID: turnID,
                    sourcePluginID: ClaudeCodePluginCore.pluginID,
                    sourceConversationID: sessionID,
                    exitCode: exitCode,
                    filePaths: filePaths,
                    status: status
                )
            ))
        }

        for record in records {
            switch record.payload {
            case .structural:
                break

            case let .summary(text):
                flushAssistant()
                appendItem(
                    lineNumber: record.lineNumber,
                    id: record.uuid ?? "summary-\(record.lineNumber)",
                    kind: .summary,
                    role: .assistant,
                    text: text,
                    timestamp: record.timestamp,
                    turnID: nil
                )

            case let .user(text, toolResults):
                flushAssistant()
                if record.isCompactSummary {
                    if let text {
                        appendItem(
                            lineNumber: record.lineNumber,
                            id: record.uuid ?? "compact-\(record.lineNumber)",
                            kind: .summary,
                            role: .assistant,
                            text: text,
                            timestamp: record.timestamp,
                            turnID: nil
                        )
                    }
                    continue
                }
                for result in toolResults {
                    guard let pending = pendingTools[result.toolUseID], !resolvedToolIDs.contains(result.toolUseID) else { continue }
                    resolvedToolIDs.insert(result.toolUseID)
                    if pending.use.name == "Bash" {
                        let command = pending.use.command ?? ""
                        let exitCode = result.exitCode
                        let body = AgentHandoffItem.commandExecutionText(
                            command: command.isEmpty ? "(bash)" : command,
                            exitCode: exitCode,
                            output: result.output
                        )
                        appendItem(
                            lineNumber: record.lineNumber,
                            id: result.toolUseID,
                            kind: .commandExecution,
                            role: .assistant,
                            text: body,
                            timestamp: record.timestamp ?? pending.timestamp,
                            turnID: pending.turnID ?? currentTurnID,
                            exitCode: exitCode,
                            status: result.isError ? "failed" : "completed"
                        )
                    } else if fileEditTools.contains(pending.use.name), let path = pending.use.filePath {
                        appendItem(
                            lineNumber: record.lineNumber,
                            id: result.toolUseID,
                            kind: .fileChange,
                            role: .assistant,
                            text: AgentHandoffItem.fileChangeText(paths: [path]),
                            timestamp: record.timestamp ?? pending.timestamp,
                            turnID: pending.turnID ?? currentTurnID,
                            filePaths: [path],
                            status: result.isError ? "failed" : "completed"
                        )
                    }
                }

                if let userText = text, !userText.hasPrefix(stopFeedbackPrefix) {
                    let turnID = record.promptID ?? record.uuid ?? "line-\(record.lineNumber)"
                    currentTurnID = turnID
                    appendItem(
                        lineNumber: record.lineNumber,
                        id: record.uuid ?? "user-\(record.lineNumber)",
                        kind: .userMessage,
                        role: .user,
                        text: userText,
                        timestamp: record.timestamp,
                        turnID: turnID
                    )
                }

            case let .assistant(messageID, texts, toolUses):
                if messageID != activeAssistantMessageID {
                    flushAssistant()
                    activeAssistantMessageID = messageID
                }
                for tool in toolUses {
                    pendingTools[tool.id] = PendingToolUse(
                        use: tool,
                        timestamp: record.timestamp,
                        turnID: currentTurnID,
                        lineNumber: record.lineNumber
                    )
                    if tool.name == "ExitPlanMode", let plan = tool.planText {
                        resolvedToolIDs.insert(tool.id)
                        appendItem(
                            lineNumber: record.lineNumber,
                            id: tool.id,
                            kind: .proposedPlan,
                            role: .assistant,
                            text: plan,
                            timestamp: record.timestamp,
                            turnID: currentTurnID
                        )
                    }
                }
                if !texts.isEmpty {
                    let joined = texts.joined(separator: "\n")
                    if record.isApiErrorMessage {
                        appendItem(
                            lineNumber: record.lineNumber,
                            id: record.uuid ?? "error-\(record.lineNumber)",
                            kind: .error,
                            role: .assistant,
                            text: joined,
                            timestamp: record.timestamp,
                            turnID: currentTurnID
                        )
                    } else if let existingIndex = activeAssistantEmittedIndex, messageID != nil {
                        activeAssistantTexts.append(joined)
                        let combined = activeAssistantTexts.joined(separator: "\n")
                        let existing = emitted[existingIndex]
                        emitted[existingIndex] = EmittedItem(
                            lineNumber: existing.lineNumber,
                            order: existing.order,
                            item: existing.item.withText(combined)
                        )
                    } else if record.lineNumber > minLine {
                        activeAssistantTexts = [joined]
                        appendItem(
                            lineNumber: record.lineNumber,
                            id: messageID ?? record.uuid ?? "assistant-\(record.lineNumber)",
                            kind: .assistantMessage,
                            role: .assistant,
                            text: joined,
                            timestamp: record.timestamp,
                            turnID: currentTurnID
                        )
                        activeAssistantEmittedIndex = emitted.indices.last
                    }
                }

            case let .systemError(message):
                flushAssistant()
                appendItem(
                    lineNumber: record.lineNumber,
                    id: record.uuid ?? "system-\(record.lineNumber)",
                    kind: .error,
                    role: .assistant,
                    text: message,
                    timestamp: record.timestamp,
                    turnID: currentTurnID
                )
            }
        }

        // Preserve unresolved Bash / file-edit calls in their original chronological position.
        for pending in pendingTools.values.sorted(by: { $0.lineNumber < $1.lineNumber }) where !resolvedToolIDs.contains(pending.use.id) {
            if pending.use.name == "Bash" {
                let command = pending.use.command ?? "(bash)"
                appendItem(
                    lineNumber: pending.lineNumber,
                    id: pending.use.id,
                    kind: .commandExecution,
                    role: .assistant,
                    text: AgentHandoffItem.commandExecutionText(command: command, exitCode: nil, output: nil),
                    timestamp: pending.timestamp,
                    turnID: pending.turnID,
                    status: "incomplete"
                )
            } else if fileEditTools.contains(pending.use.name), let path = pending.use.filePath {
                appendItem(
                    lineNumber: pending.lineNumber,
                    id: pending.use.id,
                    kind: .fileChange,
                    role: .assistant,
                    text: AgentHandoffItem.fileChangeText(paths: [path]),
                    timestamp: pending.timestamp,
                    turnID: pending.turnID,
                    filePaths: [path],
                    status: "incomplete"
                )
            }
        }

        emitted.sort { lhs, rhs in
            if lhs.lineNumber != rhs.lineNumber {
                return lhs.lineNumber < rhs.lineNumber
            }
            return lhs.order < rhs.order
        }
        return emitted.enumerated().map { $1.item.withSequence($0 + 1) }
    }

    private static func extractToolResults(from record: [String: Any]) -> [ToolResult] {
        guard let blocks = (record["message"] as? [String: Any])?["content"] as? [[String: Any]] else { return [] }
        return blocks.compactMap { block in
            guard block["type"] as? String == "tool_result", let toolUseID = block["tool_use_id"] as? String else {
                return nil
            }
            return ToolResult(
                toolUseID: toolUseID,
                isError: block["is_error"] as? Bool == true,
                output: extractToolResultText(block["content"])
            )
        }
    }

    private static func extractUserText(from record: [String: Any], allowAttachmentPlaceholder: Bool = true) -> String? {
        guard let content = (record["message"] as? [String: Any])?["content"] else { return nil }
        if let text = content as? String {
            let unwrapped = PluginWorkflowHook.submittedText(text, nativeTurnKey: "prompt_id")
            let trimmed = unwrapped.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let blocks = content as? [[String: Any]] else { return nil }
        let texts = blocks.compactMap { block -> String? in
            guard block["type"] as? String == "text", let text = block["text"] as? String else { return nil }
            let unwrapped = PluginWorkflowHook.submittedText(text, nativeTurnKey: "prompt_id")
            let trimmed = unwrapped.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if !texts.isEmpty {
            return texts.joined(separator: "\n")
        }
        guard allowAttachmentPlaceholder else { return nil }
        let hasAttachment = blocks.contains { ["image", "document"].contains($0["type"] as? String ?? "") }
        return hasAttachment ? "[Non-text attachment omitted]" : nil
    }

    private static func extractToolResultText(_ content: Any?) -> String? {
        if let text = content as? String {
            return text
        }
        guard let blocks = content as? [[String: Any]] else { return nil }
        let parts = blocks.compactMap { block -> String? in
            guard block["type"] as? String == "text" else { return nil }
            return block["text"] as? String
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    private static func parseExitCode(in output: String?) -> Int? {
        guard let output else { return nil }
        if let match = output.firstMatch(of: #/(?i)(?:exit code|exited with code)[:\s]+(-?\d+)/#) {
            return Int(match.output.1)
        }
        return nil
    }

    private static func parseLineCursor(_ cursor: String?) throws -> Int {
        guard let cursor else { return 0 }
        guard cursor.hasPrefix("line:"), let line = Int(cursor.dropFirst(5)), line > 0 else {
            throw AgentHandoffExportError("Invalid Claude Code handoff cursor '\(cursor)'.")
        }
        return line
    }
}

extension ClaudeCodePluginCore: AgentChatHistoryProviding {
    public func exportHandoffHistory(
        sessionID: String,
        projectPath _: String,
        invocation: AgentResumeInvocation?,
        afterCursor: String?
    ) async throws -> AgentHandoffExport {
        let located = try await locateHistory(sessionID: sessionID, invocation: invocation)
        return try await Self.readHandoffHistory(
            sessionID: sessionID,
            filePath: located.filePath,
            afterCursor: afterCursor
        )
    }

    @concurrent
    private nonisolated static func readHandoffHistory(
        sessionID: String,
        filePath: String,
        afterCursor: String?
    ) async throws -> AgentHandoffExport {
        try Task.checkCancellation()
        return try ClaudeContextExporter.export(
            sessionID: sessionID,
            filePath: filePath,
            afterCursor: afterCursor
        )
    }

    public func chatSource(sessionID: String, invocation: AgentResumeInvocation?) async throws -> AgentChatSource {
        let location = try await locateHistory(sessionID: sessionID, invocation: invocation)
        return ClaudeContextExporter.chatSource(sessionID: sessionID, location: location)
    }

    private func locateHistory(sessionID: String, invocation: AgentResumeInvocation?) async throws -> AgentForkHistoryLocation {
        guard UUID(uuidString: sessionID) != nil else {
            throw AgentHandoffExportError("Invalid Claude Code conversation ID.")
        }
        @Dependency(AgentForkHistoryClient.self) var history
        let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").path
        let roots: [String]
        if let invocation {
            let configured = invocation.configurationRoots["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            roots = [(configured?.isEmpty == false) ? configured! : defaultRoot]
        } else {
            let envRoot = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            roots = [defaultRoot] + ((envRoot?.isEmpty == false) ? [envRoot!] : []) + settings.additionalConfigFolders
        }
        let located: AgentForkHistoryLocation
        do {
            located = try await history.locate(sessionID, roots, .claude)
        } catch let error as AgentForkError {
            throw AgentHandoffExportError(error.localizedDescription, reason: error.reason == .historyMissing ? .historyMissing : nil)
        } catch {
            throw AgentHandoffExportError(error.localizedDescription)
        }
        return located
    }
}

extension ClaudeContextExporter {
    static func chatSource(sessionID: String, location: AgentForkHistoryLocation) -> AgentChatSource {
        AgentChatSource(path: location.filePath, root: location.root, projectionVersion: 3) { data in
            guard
                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let type = json["type"] as? String else { throw AgentChatSourceError.malformed }
            if let session = json["sessionId"] as? String, session.caseInsensitiveCompare(sessionID) != .orderedSame {
                throw AgentChatSourceError.identity
            }
            guard json["isSidechain"] as? Bool != true, let id = json["uuid"] as? String else { return nil }
            let parent = json["parentUuid"] as? String ?? json["logicalParentUuid"] as? String
            var record = AgentChatRecord(link: .init(id: id, parent: parent, leaf: type == "user" || type == "assistant"))
            if json["isCompactSummary"] as? Bool == true || json["subtype"] as? String == "compact_boundary" {
                record.parts = [.compacted]
                return record
            }
            switch compactPayload(
                type: type,
                subtype: json["subtype"] as? String,
                isMeta: json["isMeta"] as? Bool == true,
                isCompactSummary: false,
                preventContinuation: json["preventContinuation"] as? Bool == true,
                json: json
            ) {
            case .structural: break
            case .summary: record.parts = [.compacted]
            case let .systemError(message): record.parts = [.issue(message)]
            case let .user(text, results):
                if let text, !text.hasPrefix(stopFeedbackPrefix) {
                    record.input = text
                    record.inputDate = AgentTurnActivity.parseTimestamp(json["timestamp"] as? String)
                    record.nativeID = id
                    record.turnID = json["promptId"] as? String ?? id
                }
                for result in results {
                    record.parts.append(.result(id: result.toolUseID, name: nil, exit: result.exitCode, text: result.output))
                }
            case let .assistant(_, texts, tools):
                record.parts = texts.map(AgentChatRecord.Part.reply)
                for tool in tools {
                    if let plan = tool.planText {
                        record.parts.append(.activity(id: tool.id, text: plan))
                    } else {
                        record.parts.append(.call(id: tool.id, name: tool.name, command: tool.command, path: tool.filePath))
                    }
                }
            }
            return record
        }
    }
}
