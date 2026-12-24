import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import Foundation

/// Exports a verified Codex / TraeX rollout JSONL file into normalized
/// `AgentHandoffItem` records.
///
/// Validates `session_meta.id`, strips Codex system/developer wrappers and
/// encrypted reasoning traces, extracts user/assistant text, shell/exec
/// command results, `apply_patch` file changes, and respects native compaction.
public enum CodexContextExporter {
    private static let shellToolNames: Set = [
        "shell",
        "shell_command",
        "exec_command",
        "container.exec",
    ]

    private struct PendingCall: Sendable {
        let id: String
        let command: String
        let timestamp: Date?
        let turnID: String?
        let lineNumber: Int
    }

    private struct PendingPatch: Sendable {
        let id: String
        let paths: [String]
        let timestamp: Date?
        let turnID: String?
        let lineNumber: Int
    }

    private struct EmittedItem: Sendable {
        let lineNumber: Int
        let order: Int
        let item: AgentHandoffItem
    }

    private struct ContextRecord {
        let lineNumber: Int
        let bytes: Int
    }

    private struct UserTurnRecord: Sendable {
        let lineNumber: Int
        let emittedOrder: Int?
        let itemID: String?
        let nativeMessageID: String?
        let currentText: String?
        let currentSHA256: String?
        let digest: AgentHandoffUserDigest?

        func withoutLiveItem() -> Self {
            Self(
                lineNumber: lineNumber,
                emittedOrder: nil,
                itemID: nil,
                nativeMessageID: nativeMessageID,
                currentText: currentText,
                currentSHA256: currentSHA256,
                digest: digest.map {
                    AgentHandoffUserDigest(
                        promptSHA256: $0.promptSHA256,
                        nativeTurnID: $0.nativeTurnID,
                        timestamp: $0.timestamp,
                        sourcePluginID: $0.sourcePluginID,
                        sourceConversationID: $0.sourceConversationID,
                        itemID: nil
                    )
                }
            )
        }
    }

    public static func export(
        sessionID: String,
        pluginID: String = CodexDistribution.codex.pluginID,
        filePath: String,
        afterCursor: String? = nil,
        budget: AgentHandoffExportBudget = .init()
    ) throws -> AgentHandoffExport {
        guard let parsedUUID = UUID(uuidString: sessionID) else {
            throw AgentHandoffExportError("Invalid Codex conversation ID.")
        }
        let normalizedSessionID = parsedUUID.uuidString.lowercased()
        let minLine = try parseLineCursor(afterCursor)
        var sessionMatches = false
        var sawSessionMeta = false
        var malformedLines = 0
        var omittedPreCompaction = 0
        var contextUsage: AgentContextUsage?
        var contextSampleLine: Int?
        var contextRecords: [ContextRecord] = []

        var currentTurnID: String?
        var emitted: [EmittedItem] = []
        var nextOrder = 0
        var pendingCalls: [String: PendingCall] = [:]
        var pendingPatches: [String: PendingPatch] = [:]
        var emittedCallIDs = Set<String>()
        var activeUserTurns: [UserTurnRecord] = []
        var preCompactionUserTurns: [UserTurnRecord] = []
        var activeOversizedLines: [Int] = []
        var recoveredRecordBytes: Int?

        func validateRetainedState() throws {
            var retained = budget
            try retained.addRecords(contextRecords.count + activeOversizedLines.count)
            for entry in emitted {
                try retained.add(entry.item)
            }
            try retained.addRecords(pendingCalls.count + pendingPatches.count + emittedCallIDs.count)
            for call in pendingCalls.values {
                try retained.add(call.id)
                try retained.add(call.command)
                try retained.add(call.turnID)
            }
            for patch in pendingPatches.values {
                try retained.add(patch.id)
                try retained.add(patch.turnID)
                try retained.addRecords(patch.paths.count)
                for path in patch.paths {
                    try retained.add(path)
                }
            }
            for id in emittedCallIDs {
                try retained.add(id)
            }
            for turns in [activeUserTurns, preCompactionUserTurns] {
                try retained.addRecords(turns.count)
                for turn in turns {
                    try retained.add(turn.itemID)
                    try retained.add(turn.nativeMessageID)
                    try retained.add(turn.currentText)
                    try retained.add(turn.currentSHA256)
                    try retained.add(turn.digest)
                }
            }
        }

        @discardableResult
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
        ) -> Int? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            nextOrder += 1
            let assignedOrder = nextOrder
            emitted.append(EmittedItem(
                lineNumber: lineNumber,
                order: assignedOrder,
                item: AgentHandoffItem(
                    id: id,
                    sequence: assignedOrder,
                    kind: kind,
                    role: role,
                    text: trimmed,
                    timestamp: timestamp,
                    nativeTurnID: turnID,
                    sourcePluginID: pluginID,
                    sourceConversationID: sessionID,
                    exitCode: exitCode,
                    filePaths: filePaths,
                    status: status
                )
            ))
            return assignedOrder
        }

        func makeUserDigest(text: String, turnID: String?, timestamp: Date?, itemID: String? = nil) -> AgentHandoffUserDigest {
            let normalized = AgentHandoffBuilder.normalizedPromptForDigest(text)
            return AgentHandoffUserDigest(
                promptSHA256: AgentHandoffBuilder.sha256Hex(normalized),
                nativeTurnID: turnID,
                timestamp: timestamp,
                sourcePluginID: pluginID,
                sourceConversationID: sessionID,
                itemID: itemID
            )
        }

        func rollbackLastUserTurns(_ numTurns: Int) {
            guard numTurns > 0 else { return }
            if numTurns > activeUserTurns.count {
                // Rollback crossed past every post-compaction active user turn into
                // or past the prior compaction boundary: discard both the active
                // compacted history and any pre-compaction handoff digests.
                emitted.removeAll(keepingCapacity: true)
                activeUserTurns.removeAll(keepingCapacity: true)
                preCompactionUserTurns.removeAll(keepingCapacity: true)
                activeOversizedLines.removeAll(keepingCapacity: true)
                pendingCalls.removeAll(keepingCapacity: true)
                pendingPatches.removeAll(keepingCapacity: true)
                emittedCallIDs.removeAll(keepingCapacity: true)
                contextRecords.removeAll(keepingCapacity: true)
                return
            }

            let targetPosition = activeUserTurns.count - numTurns
            let cutoffTurn = activeUserTurns[targetPosition]
            let droppedDigests = Set(activeUserTurns[targetPosition...].compactMap { $0.digest?.promptSHA256 })
            activeUserTurns.removeSubrange(targetPosition...)

            if let order = cutoffTurn.emittedOrder, let cutoffIndex = emitted.firstIndex(where: { $0.order == order }) {
                let droppedIDs = Set(emitted[cutoffIndex...].map(\.item.id))
                emitted.removeSubrange(cutoffIndex...)
                emittedCallIDs.subtract(droppedIDs)
            } else {
                var droppedIDs = Set<String>()
                emitted.removeAll { entry in
                    if entry.lineNumber >= cutoffTurn.lineNumber {
                        droppedIDs.insert(entry.item.id)
                        return true
                    }
                    return false
                }
                emittedCallIDs.subtract(droppedIDs)
            }

            if !droppedDigests.isEmpty {
                preCompactionUserTurns.removeAll { turn in
                    turn.digest.map { droppedDigests.contains($0.promptSHA256) } == true
                }
            }
            activeOversizedLines.removeAll { $0 >= cutoffTurn.lineNumber }
            pendingCalls = pendingCalls.filter { $0.value.lineNumber < cutoffTurn.lineNumber }
            pendingPatches = pendingPatches.filter { $0.value.lineNumber < cutoffTurn.lineNumber }
            contextRecords.removeAll { $0.lineNumber >= cutoffTurn.lineNumber }
        }

        let readResult = try AgentHandoffJSONLReader.read(
            path: filePath,
            recoverOversizedImages: true,
            onRecoveredLine: { _, bytes in recoveredRecordBytes = bytes },
            onOversizedLine: { lineNumber, fields in
                guard sessionMatches else { return }
                activeOversizedLines.append(lineNumber)
                // An omitted native row cannot be measured safely. A later
                // usage sample or verified compaction may supersede it.
                contextRecords.append(.init(lineNumber: lineNumber, bytes: Int.max))
                guard let fields else { return }
                let type = fields["type"]
                if type == "compacted" {
                    throw AgentHandoffExportError("The Codex rollout contains an oversized compaction record that cannot be safely handed off.")
                }
                if
                    type == "response_item",
                    fields["payload.type"] == "message",
                    fields["payload.role"] == "user" {
                    let hasImage = fields["payload.has_image"] == "true"
                    let prefix = (fields["payload.text_prefix"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if hasImage || !isCodexSystemBoilerplatePrefix(prefix) {
                        // Preserve the native user-turn boundary even when the >4 MiB
                        // image/text payload itself is omitted so a later
                        // `thread_rolled_back` never over-deletes an earlier turn.
                        activeUserTurns.append(UserTurnRecord(
                            lineNumber: lineNumber,
                            emittedOrder: nil,
                            itemID: nil,
                            nativeMessageID: fields["payload.id"],
                            currentText: nil,
                            currentSHA256: nil,
                            digest: nil
                        ))
                    }
                }
            },
            validateRetainedState: validateRetainedState
        ) { lineNumber, lineData in
            let sourceBytes = recoveredRecordBytes ?? lineData.count
            recoveredRecordBytes = nil
            guard let record = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                malformedLines += 1
                if sessionMatches {
                    contextRecords.append(.init(lineNumber: lineNumber, bytes: Int.max))
                }
                return
            }
            guard let type = record["type"] as? String else { return }
            let payload = record["payload"] as? [String: Any] ?? [:]
            let timestamp = AgentTurnActivity.parseTimestamp(record["timestamp"] as? String)

            if type == "session_meta" {
                sawSessionMeta = true
                sessionMatches = (payload["id"] as? String)?.lowercased() == normalizedSessionID
                return
            }
            guard sessionMatches else { return }

            if type == "response_item" {
                // Budget native context independently of portable-history filters:
                // MCP/custom tool arguments, results and other native content all
                // occupy the target window even when they are not exported.
                contextRecords.append(.init(lineNumber: lineNumber, bytes: sourceBytes))
            }

            switch type {
            case "turn_context":
                let model = payload["model"] as? String
                if model != contextUsage?.model {
                    contextUsage = AgentContextUsage(model: model)
                    contextSampleLine = nil
                }
                if let turnID = payload["turn_id"] as? String, !turnID.isEmpty {
                    currentTurnID = turnID
                }

            case "compacted":
                contextUsage = AgentContextUsage(model: contextUsage?.model, windowTokens: contextUsage?.windowTokens)
                contextSampleLine = nil
                let summary = (payload["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let replacement = payload["replacement_history"] as? [[String: Any]] ?? []
                let extractedReplacements = replacement.enumerated().compactMap { index, item -> (index: Int, nativeID: String?, role: AgentHandoffItem.Role, text: String)? in
                    guard let extracted = extractResponseMessage(item) else { return nil }
                    let nativeID = (item["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    return (index, nativeID, extracted.role, extracted.text)
                }
                // Only discard prior items when compaction yields a non-empty summary
                // or at least one user/assistant replacement message.
                if (summary?.isEmpty == false) || !extractedReplacements.isEmpty {
                    contextRecords = [.init(lineNumber: lineNumber, bytes: sourceBytes)]
                    // Match retained replacement user messages back to their original
                    // pre-compaction turns so message identity (`itemID`), original
                    // `nativeTurnID`, and original pre-truncation prompt digest stay
                    // bound across compaction — even when Codex truncates the message
                    // body under `COMPACT_USER_MESSAGE_MAX_TOKENS`.
                    let userReplacementOffsets = extractedReplacements.indices.filter { idx in
                        extractedReplacements[idx].role == .user && !isCodexCompactionSummary(extractedReplacements[idx].text)
                    }
                    var matchedSourceByReplacementOffset: [Int: (activeIndex: Int?, turn: UserTurnRecord)] = [:]
                    var claimedActiveIndices = Set<Int>()
                    var claimedPreIndices = Set<Int>()

                    // Tier 1: exact native Codex message `id` match (authoritative even when text was truncated).
                    for repOffset in userReplacementOffsets {
                        guard let nativeID = extractedReplacements[repOffset].nativeID else { continue }
                        if
                            let activeIndex = activeUserTurns.indices.first(where: {
                                !claimedActiveIndices.contains($0) && activeUserTurns[$0].nativeMessageID == nativeID
                            }) {
                            claimedActiveIndices.insert(activeIndex)
                            matchedSourceByReplacementOffset[repOffset] = (activeIndex, activeUserTurns[activeIndex])
                        } else if
                            let preIndex = preCompactionUserTurns.indices.first(where: {
                                !claimedPreIndices.contains($0) && preCompactionUserTurns[$0].nativeMessageID == nativeID
                            }) {
                            claimedPreIndices.insert(preIndex)
                            matchedSourceByReplacementOffset[repOffset] = (nil, preCompactionUserTurns[preIndex])
                        }
                    }

                    // Tier 2: exact normalized prompt SHA-256 match (verbatim retained message without native `id`).
                    for repOffset in userReplacementOffsets where matchedSourceByReplacementOffset[repOffset] == nil {
                        let sha = AgentHandoffBuilder.sha256Hex(AgentHandoffBuilder.normalizedPromptForDigest(extractedReplacements[repOffset].text))
                        if
                            let activeIndex = activeUserTurns.indices.first(where: {
                                !claimedActiveIndices.contains($0)
                                    && (activeUserTurns[$0].currentSHA256 == sha || activeUserTurns[$0].digest?.promptSHA256 == sha)
                            }) {
                            claimedActiveIndices.insert(activeIndex)
                            matchedSourceByReplacementOffset[repOffset] = (activeIndex, activeUserTurns[activeIndex])
                        } else if
                            let preIndex = preCompactionUserTurns.indices.first(where: {
                                !claimedPreIndices.contains($0)
                                    && (preCompactionUserTurns[$0].currentSHA256 == sha || preCompactionUserTurns[$0].digest?.promptSHA256 == sha)
                            }) {
                            claimedPreIndices.insert(preIndex)
                            matchedSourceByReplacementOffset[repOffset] = (nil, preCompactionUserTurns[preIndex])
                        }
                    }

                    // Tier 3: Codex `build_compacted_history` keeps a suffix of user
                    // turns and may middle/prefix/suffix-truncate the boundary turn
                    // when no native `id` is present. Corroborate the aligned suffix
                    // slot against the prior turn's text.
                    let keptUserCount = userReplacementOffsets.count
                    for (positionInKept, repOffset) in userReplacementOffsets.enumerated()
                        where matchedSourceByReplacementOffset[repOffset] == nil {
                        let suffixIndex = activeUserTurns.count - (keptUserCount - positionInKept)
                        guard
                            suffixIndex >= 0,
                            suffixIndex < activeUserTurns.count,
                            !claimedActiveIndices.contains(suffixIndex),
                            let priorText = activeUserTurns[suffixIndex].currentText,
                            isTruncatedVariant(extractedReplacements[repOffset].text, of: priorText) else {
                            continue
                        }
                        claimedActiveIndices.insert(suffixIndex)
                        matchedSourceByReplacementOffset[repOffset] = (suffixIndex, activeUserTurns[suffixIndex])
                    }

                    // Drop pre-compaction entries that were resurrected verbatim into
                    // `replacement_history`, and move only truly pruned active turns
                    // into `preCompactionUserTurns`.
                    if !claimedPreIndices.isEmpty {
                        preCompactionUserTurns = preCompactionUserTurns.enumerated()
                            .filter { !claimedPreIndices.contains($0.offset) }
                            .map(\.element)
                    }
                    for (activeIndex, turn) in activeUserTurns.enumerated() where !claimedActiveIndices.contains(activeIndex) {
                        preCompactionUserTurns.append(turn.withoutLiveItem())
                    }

                    omittedPreCompaction += emitted.count + activeOversizedLines.count
                    emitted.removeAll(keepingCapacity: true)
                    activeUserTurns.removeAll(keepingCapacity: true)
                    activeOversizedLines.removeAll(keepingCapacity: true)
                    pendingCalls.removeAll(keepingCapacity: true)
                    pendingPatches.removeAll(keepingCapacity: true)
                    emittedCallIDs.removeAll(keepingCapacity: true)

                    // Emit retained user/assistant replacement messages BEFORE the
                    // compaction summary (matching Codex's `build_compacted_history`
                    // order) so rolling back a retained turn also drops the summary
                    // built from it.
                    for (repOffset, entry) in extractedReplacements.enumerated() {
                        let isSummaryReplacement = entry.role == .user && isCodexCompactionSummary(entry.text)
                        let matchedTurn = matchedSourceByReplacementOffset[repOffset]?.turn
                        let resolvedItemID = matchedTurn?.itemID ?? entry.nativeID ?? "compacted-\(lineNumber)-\(entry.index)"
                        let resolvedTurnID = matchedTurn?.digest?.nativeTurnID ?? currentTurnID
                        let resolvedTimestamp = matchedTurn?.digest?.timestamp ?? timestamp
                        let order = appendItem(
                            lineNumber: lineNumber,
                            id: resolvedItemID,
                            kind: isSummaryReplacement ? .summary : (entry.role == .user ? .userMessage : .assistantMessage),
                            role: isSummaryReplacement ? .assistant : entry.role,
                            text: entry.text,
                            timestamp: resolvedTimestamp,
                            turnID: resolvedTurnID
                        )
                        if entry.role == .user, !isSummaryReplacement, let order {
                            let currentSHA = AgentHandoffBuilder.sha256Hex(AgentHandoffBuilder.normalizedPromptForDigest(entry.text))
                            let preservedDigest: AgentHandoffUserDigest
                            if let priorDigest = matchedTurn?.digest {
                                preservedDigest = AgentHandoffUserDigest(
                                    promptSHA256: priorDigest.promptSHA256,
                                    nativeTurnID: priorDigest.nativeTurnID,
                                    timestamp: priorDigest.timestamp,
                                    sourcePluginID: priorDigest.sourcePluginID,
                                    sourceConversationID: priorDigest.sourceConversationID,
                                    itemID: resolvedItemID
                                )
                            } else {
                                preservedDigest = makeUserDigest(
                                    text: entry.text,
                                    turnID: resolvedTurnID,
                                    timestamp: resolvedTimestamp,
                                    itemID: resolvedItemID
                                )
                            }
                            activeUserTurns.append(UserTurnRecord(
                                lineNumber: lineNumber,
                                emittedOrder: order,
                                itemID: resolvedItemID,
                                nativeMessageID: entry.nativeID ?? matchedTurn?.nativeMessageID,
                                currentText: entry.text,
                                currentSHA256: currentSHA,
                                digest: preservedDigest
                            ))
                        }
                    }
                    if let summary, !summary.isEmpty {
                        appendItem(
                            lineNumber: lineNumber,
                            id: "compacted-\(lineNumber)",
                            kind: .summary,
                            role: .assistant,
                            text: summary,
                            timestamp: timestamp,
                            turnID: currentTurnID
                        )
                    }
                }

            case "response_item":
                let itemType = payload["type"] as? String
                switch itemType {
                case "reasoning":
                    // Never export encrypted or internal reasoning traces.
                    break

                case "message":
                    if let extracted = extractResponseMessage(payload) {
                        let nativeID = (payload["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        let itemID = nativeID ?? "msg-\(lineNumber)"
                        let order = appendItem(
                            lineNumber: lineNumber,
                            id: itemID,
                            kind: extracted.role == .user ? .userMessage : .assistantMessage,
                            role: extracted.role,
                            text: extracted.text,
                            timestamp: timestamp,
                            turnID: currentTurnID
                        )
                        if extracted.role == .user, let order {
                            let digest = makeUserDigest(
                                text: extracted.text,
                                turnID: currentTurnID,
                                timestamp: timestamp,
                                itemID: itemID
                            )
                            activeUserTurns.append(UserTurnRecord(
                                lineNumber: lineNumber,
                                emittedOrder: order,
                                itemID: itemID,
                                nativeMessageID: nativeID,
                                currentText: extracted.text,
                                currentSHA256: digest.promptSHA256,
                                digest: digest
                            ))
                        }
                    }

                case "function_call",
                     "custom_tool_call":
                    guard let callID = payload["call_id"] as? String, let name = payload["name"] as? String else { break }
                    if shellToolNames.contains(name) {
                        let command = extractShellCommand(from: payload) ?? name
                        pendingCalls[callID] = PendingCall(
                            id: callID,
                            command: command,
                            timestamp: timestamp,
                            turnID: currentTurnID,
                            lineNumber: lineNumber
                        )
                    } else if name == "apply_patch" {
                        let patchText = (payload["input"] as? String)
                            ?? extractPatchArgument(payload["arguments"])
                        let paths = patchText.map(parseApplyPatchPaths) ?? []
                        if !paths.isEmpty {
                            pendingPatches[callID] = PendingPatch(
                                id: callID,
                                paths: paths,
                                timestamp: timestamp,
                                turnID: currentTurnID,
                                lineNumber: lineNumber
                            )
                        }
                    }

                case "function_call_output",
                     "custom_tool_call_output":
                    guard let callID = payload["call_id"] as? String, !emittedCallIDs.contains(callID) else { break }
                    if let pending = pendingCalls[callID] {
                        emittedCallIDs.insert(callID)
                        let parsed = parseToolOutput(payload["output"])
                        let text = AgentHandoffItem.commandExecutionText(
                            command: pending.command,
                            exitCode: parsed.exitCode,
                            output: parsed.output
                        )
                        appendItem(
                            lineNumber: lineNumber,
                            id: callID,
                            kind: .commandExecution,
                            role: .assistant,
                            text: text,
                            timestamp: timestamp ?? pending.timestamp,
                            turnID: pending.turnID ?? currentTurnID,
                            exitCode: parsed.exitCode,
                            status: parsed.exitCode.map { $0 == 0 ? "completed" : "failed" }
                        )
                    } else if let pending = pendingPatches[callID] {
                        emittedCallIDs.insert(callID)
                        let parsed = parseToolOutput(payload["output"])
                        let failed = isPatchFailure(parsed)
                        appendItem(
                            lineNumber: lineNumber,
                            id: callID,
                            kind: .fileChange,
                            role: .assistant,
                            text: AgentHandoffItem.fileChangeText(paths: pending.paths),
                            timestamp: timestamp ?? pending.timestamp,
                            turnID: pending.turnID ?? currentTurnID,
                            filePaths: pending.paths,
                            status: failed ? "failed" : "completed"
                        )
                    }

                default:
                    break
                }

            case "event_msg":
                if let turnID = payload["turn_id"] as? String, !turnID.isEmpty {
                    currentTurnID = turnID
                }
                switch payload["type"] as? String {
                case "token_count":
                    if let info = payload["info"] as? [String: Any] {
                        let usage = info["last_token_usage"] as? [String: Any]
                        contextUsage = AgentContextUsage(
                            model: contextUsage?.model,
                            windowTokens: info["model_context_window"] as? Int,
                            usedTokens: usage?["total_tokens"] as? Int
                        )
                        contextSampleLine = contextUsage?.usedTokens == nil ? nil : lineNumber
                    }

                case "thread_rolled_back":
                    contextUsage = AgentContextUsage(model: contextUsage?.model, windowTokens: contextUsage?.windowTokens)
                    contextSampleLine = nil
                    guard let numTurns = parseRollbackTurnCount(payload["num_turns"]) else {
                        throw AgentHandoffExportError("The Codex rollout contains an invalid thread_rolled_back event and cannot be safely handed off.")
                    }
                    rollbackLastUserTurns(numTurns)

                case "turn_aborted":
                    let reason = (payload["reason"] as? String) ?? "Turn was interrupted."
                    appendItem(
                        lineNumber: lineNumber,
                        id: "aborted-\(lineNumber)",
                        kind: .interrupted,
                        role: .assistant,
                        text: reason,
                        timestamp: timestamp,
                        turnID: currentTurnID,
                        status: "interrupted"
                    )

                case "task_complete",
                     "turn_complete":
                    if let error = payload["error"], !(error is NSNull) {
                        let message = (error as? [String: Any])?["message"] as? String
                            ?? (error as? String)
                            ?? "The native Codex turn completed with an error."
                        appendItem(
                            lineNumber: lineNumber,
                            id: "error-\(lineNumber)",
                            kind: .error,
                            role: .assistant,
                            text: message,
                            timestamp: timestamp,
                            turnID: currentTurnID,
                            status: "failed"
                        )
                    }

                case "item_completed":
                    guard
                        (payload["thread_id"] as? String).map({ $0.lowercased() == normalizedSessionID }) ?? true,
                        let item = payload["item"] as? [String: Any],
                        let itemID = item["id"] as? String,
                        !emittedCallIDs.contains(itemID) else { break }
                    switch item["type"] as? String {
                    case "CommandExecution":
                        let command = (item["command"] as? String)
                            ?? ((item["parsed_cmd"] as? [[String: Any]])?.first?["cmd"] as? String)
                            ?? "(command)"
                        let exitCode = item["exit_code"] as? Int ?? item["exitCode"] as? Int
                        let output = item["aggregated_output"] as? String ?? item["output"] as? String
                        emittedCallIDs.insert(itemID)
                        appendItem(
                            lineNumber: lineNumber,
                            id: itemID,
                            kind: .commandExecution,
                            role: .assistant,
                            text: AgentHandoffItem.commandExecutionText(command: command, exitCode: exitCode, output: output),
                            timestamp: timestamp,
                            turnID: currentTurnID,
                            exitCode: exitCode,
                            status: item["status"] as? String
                        )
                    case "FileChange":
                        let changes = item["changes"] as? [[String: Any]] ?? []
                        let paths = changes.compactMap { $0["path"] as? String }.filter { !$0.isEmpty }
                        if !paths.isEmpty {
                            emittedCallIDs.insert(itemID)
                            appendItem(
                                lineNumber: lineNumber,
                                id: itemID,
                                kind: .fileChange,
                                role: .assistant,
                                text: AgentHandoffItem.fileChangeText(paths: paths),
                                timestamp: timestamp,
                                turnID: currentTurnID,
                                filePaths: paths,
                                status: item["status"] as? String
                            )
                        }
                    default:
                        break
                    }

                default:
                    break
                }

            default:
                break
            }
        }

        if readResult.totalLines > 0, !sawSessionMeta || !sessionMatches {
            throw AgentHandoffExportError("The Codex rollout does not belong to conversation \(sessionID).")
        }

        // Preserve unresolved shell calls and patches at their original line chronology.
        for pending in pendingCalls.values.sorted(by: { $0.lineNumber < $1.lineNumber }) where !emittedCallIDs.contains(pending.id) {
            appendItem(
                lineNumber: pending.lineNumber,
                id: pending.id,
                kind: .commandExecution,
                role: .assistant,
                text: AgentHandoffItem.commandExecutionText(command: pending.command, exitCode: nil, output: nil),
                timestamp: pending.timestamp,
                turnID: pending.turnID,
                status: "incomplete"
            )
        }
        for pending in pendingPatches.values.sorted(by: { $0.lineNumber < $1.lineNumber }) where !emittedCallIDs.contains(pending.id) {
            appendItem(
                lineNumber: pending.lineNumber,
                id: pending.id,
                kind: .fileChange,
                role: .assistant,
                text: AgentHandoffItem.fileChangeText(paths: pending.paths),
                timestamp: pending.timestamp,
                turnID: pending.turnID,
                filePaths: pending.paths,
                status: "incomplete"
            )
        }

        try validateRetainedState()
        emitted.sort { lhs, rhs in
            if lhs.lineNumber != rhs.lineNumber {
                return lhs.lineNumber < rhs.lineNumber
            }
            return lhs.order < rhs.order
        }
        let filteredItems = emitted
            .filter { $0.lineNumber > minLine }
            .enumerated()
            .map { $1.item.withSequence($0 + 1) }

        let unsampled = contextRecords.filter { $0.lineNumber > (contextSampleLine ?? 0) }
        var used = contextSampleLine == nil ? 0 : (contextUsage?.usedTokens ?? 0)
        for record in unsampled {
            used = used > Int.max - record.bytes ? Int.max : used + record.bytes
        }
        contextUsage = AgentContextUsage(model: contextUsage?.model, windowTokens: contextUsage?.windowTokens, usedTokens: used, usedTokensEstimated: contextSampleLine == nil || !unsampled.isEmpty)

        let filteredItemIDs = Set(filteredItems.map(\.id))
        var exportedDigests = preCompactionUserTurns.compactMap(\.digest)
        // For surviving active turns whose body was truncated during compaction
        // (so `currentSHA256 != digest.promptSHA256`), emit their original
        // verified digest bound to `itemID`. Because this is derived from
        // surviving `activeUserTurns`, any rolled-back turn leaves zero stale
        // digests, and any surviving truncated turn is replaced in place.
        for turn in activeUserTurns {
            guard let digest = turn.digest, let currentSHA = turn.currentSHA256, currentSHA != digest.promptSHA256 else {
                continue
            }
            let liveItemID = turn.itemID.flatMap { filteredItemIDs.contains($0) ? $0 : nil }
            exportedDigests.append(AgentHandoffUserDigest(
                promptSHA256: digest.promptSHA256,
                nativeTurnID: digest.nativeTurnID,
                timestamp: digest.timestamp,
                sourcePluginID: digest.sourcePluginID,
                sourceConversationID: digest.sourceConversationID,
                itemID: liveItemID
            ))
        }

        return AgentHandoffExport(
            pluginID: pluginID,
            conversationID: sessionID,
            items: filteredItems,
            evidence: readResult.evidence,
            omittedAtSource: activeOversizedLines.count + malformedLines + omittedPreCompaction,
            preCompactionUserDigests: exportedDigests,
            contextUsage: contextUsage
        )
    }

    private static func parseRollbackTurnCount(_ raw: Any?) -> Int? {
        guard let raw else { return nil }
        #if canImport(CoreFoundation)
            if let number = raw as? NSNumber {
                guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
                let value = number.doubleValue
                guard value.isFinite, value == floor(value), value >= 0, value <= Double(Int.max) else {
                    return nil
                }
                return Int(value)
            }
        #endif
        if let value = raw as? Int, value >= 0 {
            return value
        }
        return nil
    }

    private static func extractResponseMessage(_ payload: [String: Any]) -> (role: AgentHandoffItem.Role, text: String)? {
        guard let roleRaw = payload["role"] as? String else { return nil }
        let role: AgentHandoffItem.Role
        switch roleRaw {
        case "user": role = .user
        case "assistant": role = .assistant
        default:
            // Exclude developer/system instructions injected by Codex CLI.
            return nil
        }

        var parts: [String] = []
        var imageCount = 0
        if let content = payload["content"] as? [[String: Any]] {
            var index = 0
            while index < content.count {
                let block = content[index]
                let blockType = block["type"] as? String
                if
                    blockType == "input_text" || blockType == "output_text" || blockType == "text",
                    let value = block["text"] as? String {
                    if
                        role == .user,
                        value.wholeMatch(of: #/<image name=\[Image #[1-9][0-9]*\] path="[^"]+">/#) != nil,
                        index + 2 < content.count,
                        content[index + 1]["type"] as? String == "input_image",
                        content[index + 2]["type"] as? String == "input_text",
                        content[index + 2]["text"] as? String == "</image>" {
                        imageCount += 1
                        index += 3
                        continue
                    }
                    parts.append(value)
                } else if blockType == "input_image" {
                    imageCount += 1
                }
                index += 1
            }
        } else if let text = payload["content"] as? String {
            parts.append(text)
        }

        let joined = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if joined.isEmpty {
            return imageCount > 0 ? (role, "[Non-text attachment omitted]") : nil
        }
        if role == .user, isCodexSystemBoilerplate(joined) {
            return nil
        }
        return (role, joined)
    }

    /// Codex CLI persists startup instruction and environment blocks as synthetic
    /// `role: "user"` items; skip them so foreign system prompts are never replayed.
    private static func isCodexSystemBoilerplate(_ text: String) -> Bool {
        let wrappers: [(String, String)] = [
            ("<environment_context>", "</environment_context>"),
            ("<permissions instructions>", "</permissions instructions>"),
            ("<INSTRUCTIONS>", "</INSTRUCTIONS>"),
            ("<collaboration_mode>", "</collaboration_mode>"),
        ]
        for (open, close) in wrappers where text.hasPrefix(open) && text.hasSuffix(close) {
            return true
        }
        if text.hasPrefix("# AGENTS.md instructions for "), text.contains("<INSTRUCTIONS>") {
            return true
        }
        return false
    }

    private static func isCodexSystemBoilerplatePrefix(_ prefix: String) -> Bool {
        guard !prefix.isEmpty else { return false }
        let prefixes = [
            "<environment_context>",
            "<permissions instructions>",
            "<INSTRUCTIONS>",
            "<collaboration_mode>",
            "# AGENTS.md instructions for ",
        ]
        return prefixes.contains { prefix.hasPrefix($0) }
    }

    private static func isCodexCompactionSummary(_ text: String) -> Bool {
        text.hasPrefix("Another language model started to solve this problem and produced a summary")
    }

    private static func isTruncatedVariant(_ candidate: String, of original: String) -> Bool {
        let trimmedCandidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOriginal = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCandidate.isEmpty, trimmedCandidate.count < trimmedOriginal.count else {
            return false
        }
        let anchorLength = min(24, trimmedCandidate.count, trimmedOriginal.count)
        guard anchorLength >= 8 else { return false }
        return trimmedOriginal.hasPrefix(trimmedCandidate.prefix(anchorLength))
            || trimmedOriginal.hasSuffix(trimmedCandidate.suffix(anchorLength))
    }

    private static func extractShellCommand(from payload: [String: Any]) -> String? {
        if
            let rawArguments = payload["arguments"] as? String,
            let data = rawArguments.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return shellCommandFromArguments(object)
        }
        if let object = payload["arguments"] as? [String: Any] {
            return shellCommandFromArguments(object)
        }
        if let input = payload["input"] as? String, !input.isEmpty {
            return input
        }
        return nil
    }

    private static func shellCommandFromArguments(_ arguments: [String: Any]) -> String? {
        if let cmd = arguments["cmd"] as? String, !cmd.isEmpty {
            return cmd
        }
        if let command = arguments["command"] as? String, !command.isEmpty {
            return command
        }
        if let commandArray = arguments["command"] as? [String], !commandArray.isEmpty {
            return commandArray.joined(separator: " ")
        }
        return nil
    }

    private static func extractPatchArgument(_ raw: Any?) -> String? {
        if let text = raw as? String {
            if
                let data = text.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let patch = object["patch"] as? String ?? object["input"] as? String {
                return patch
            }
            return text
        }
        if let object = raw as? [String: Any] {
            return object["patch"] as? String ?? object["input"] as? String
        }
        return nil
    }

    static func parseApplyPatchPaths(_ patch: String) -> [String] {
        let prefixes = [
            "*** Update File: ",
            "*** Add File: ",
            "*** Delete File: ",
            "*** Move to: ",
        ]
        var seen = Set<String>()
        var paths: [String] = []
        for line in patch.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            for prefix in prefixes where trimmed.hasPrefix(prefix) {
                let path = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if !path.isEmpty, seen.insert(path).inserted {
                    paths.append(path)
                }
            }
        }
        return paths
    }

    private static func isPatchFailure(_ parsed: (exitCode: Int?, output: String?)) -> Bool {
        if let code = parsed.exitCode, code != 0 {
            return true
        }
        if let output = parsed.output?.lowercased() {
            if output.contains("apply_patch verification failed") || output.contains("patch failed") || output.contains("rejected") {
                return true
            }
        }
        return false
    }

    private static func parseToolOutput(_ raw: Any?) -> (exitCode: Int?, output: String?) {
        let text: String
        if let string = raw as? String {
            text = string
        } else if let blocks = raw as? [[String: Any]] {
            let parts = blocks.compactMap { block -> String? in
                let type = block["type"] as? String
                guard type == nil || type == "input_text" || type == "output_text" || type == "text" else { return nil }
                return block["text"] as? String
            }
            guard !parts.isEmpty else { return (nil, nil) }
            text = parts.joined(separator: "\n")
        } else {
            return (nil, nil)
        }
        if
            let data = text.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let output = object["output"] as? String
            let exitCode = (object["metadata"] as? [String: Any])?["exit_code"] as? Int
                ?? object["exit_code"] as? Int
            if output != nil || exitCode != nil {
                return (exitCode, output)
            }
        }
        let exitCode: Int? = if let match = text.firstMatch(of: #/(?i)(?:exit code|exited with code)[:\s]+(-?\d+)/#) {
            Int(match.output.1)
        } else {
            nil
        }
        return (exitCode, text)
    }

    private static func parseLineCursor(_ cursor: String?) throws -> Int {
        guard let cursor else { return 0 }
        guard cursor.hasPrefix("line:"), let line = Int(cursor.dropFirst(5)), line > 0 else {
            throw AgentHandoffExportError("Invalid Codex handoff cursor '\(cursor)'.")
        }
        return line
    }
}

extension CodexPluginCore: AgentChatHistoryProviding {
    public func exportHandoffHistory(
        sessionID: String,
        projectPath _: String,
        invocation: AgentResumeInvocation?,
        afterCursor: String?
    ) async throws -> AgentHandoffExport {
        let located = try await locateHistory(sessionID: sessionID, invocation: invocation)
        return try await Self.readHandoffHistory(
            sessionID: sessionID,
            pluginID: distribution.pluginID,
            filePath: located.filePath,
            afterCursor: afterCursor
        )
    }

    @concurrent
    private nonisolated static func readHandoffHistory(sessionID: String, pluginID: String, filePath: String, afterCursor: String?) async throws -> AgentHandoffExport {
        try Task.checkCancellation()
        return try CodexContextExporter.export(sessionID: sessionID, pluginID: pluginID, filePath: filePath, afterCursor: afterCursor)
    }

    public func chatSource(sessionID: String, invocation: AgentResumeInvocation?) async throws -> AgentChatSource {
        let location = try await locateHistory(sessionID: sessionID, invocation: invocation)
        return CodexContextExporter.chatSource(sessionID: sessionID, location: location)
    }

    private func locateHistory(sessionID: String, invocation: AgentResumeInvocation?) async throws -> AgentForkHistoryLocation {
        guard UUID(uuidString: sessionID) != nil else {
            throw AgentHandoffExportError("Invalid Codex conversation ID.")
        }
        @Dependency(AgentForkHistoryClient.self) var history
        let roots: [String]
        if let invocation {
            let configured = invocation.configurationRoots[distribution.homeVariable]?.trimmingCharacters(in: .whitespacesAndNewlines)
            roots = [(configured?.isEmpty == false) ? configured! : distribution.defaultHome(environment: [:]).path]
        } else {
            roots = codexHomeRoots().map(\.path)
        }
        let located: AgentForkHistoryLocation
        do {
            located = try await history.locate(sessionID, roots, distribution.historyLayout)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AgentForkError {
            throw AgentHandoffExportError(error.localizedDescription, reason: error.reason == .historyMissing ? .historyMissing : nil)
        } catch {
            throw AgentHandoffExportError(error.localizedDescription)
        }
        return located
    }
}

extension CodexContextExporter {
    static func chatSource(sessionID: String, location: AgentForkHistoryLocation) -> AgentChatSource {
        let session = sessionID.lowercased()
        return AgentChatSource(path: location.filePath, root: location.root, projectionVersion: 3, validateHeader: { data in
            guard
                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                json["type"] as? String == "session_meta",
                let payload = json["payload"] as? [String: Any],
                (payload["id"] as? String)?.lowercased() == session else { throw AgentChatSourceError.identity }
        }) { data in
            guard
                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let type = json["type"] as? String else { throw AgentChatSourceError.malformed }
            let payload = json["payload"] as? [String: Any] ?? [:]
            switch type {
            case "session_meta":
                guard (payload["id"] as? String)?.lowercased() == session else { throw AgentChatSourceError.identity }
            case "compacted":
                return .init(parts: [.compacted])
            case "turn_context":
                if let turn = payload["turn_id"] as? String {
                    return .init(turnID: turn)
                }
            case "response_item":
                let id = payload["call_id"] as? String
                switch payload["type"] as? String {
                case "message":
                    guard let message = extractResponseMessage(payload) else { return nil }
                    if message.role == .user {
                        return .init(input: CodexQuestionTranscript.reply(message.text) ?? message.text, inputDate: AgentTurnActivity.parseTimestamp(json["timestamp"] as? String), nativeID: payload["id"] as? String)
                    }
                    return .init(parts: [.reply(message.text)])
                case "function_call",
                     "custom_tool_call":
                    guard let id, let name = payload["name"] as? String else { return nil }
                    if let question = CodexQuestionTranscript.question(name: name, arguments: payload["arguments"] ?? payload["input"] ?? [:]) {
                        return .init(parts: [.reply(question)])
                    }
                    if shellToolNames.contains(name) {
                        return .init(parts: [.call(id: id, name: name, command: extractShellCommand(from: payload) ?? name, path: nil)])
                    }
                    if name == "apply_patch", let patch = payload["input"] as? String ?? extractPatchArgument(payload["arguments"]) {
                        let paths = parseApplyPatchPaths(patch)
                        if !paths.isEmpty {
                            return .init(parts: [.activity(id: id, text: AgentHandoffItem.fileChangeText(paths: paths))])
                        }
                    }
                case "function_call_output",
                     "custom_tool_call_output":
                    guard let id else { return nil }
                    let result = parseToolOutput(payload["output"])
                    return .init(parts: [.result(id: id, name: nil, exit: result.exitCode, text: result.output)])
                default: break
                }
            case "event_msg":
                if let thread = payload["thread_id"] as? String, thread.lowercased() != session {
                    return nil
                }
                let turn = payload["turn_id"] as? String
                switch payload["type"] as? String {
                case "thread_rolled_back":
                    guard
                        let number = payload["num_turns"] as? Int, number < Int.max / 2,
                        let count = parseRollbackTurnCount(payload["num_turns"]) else { throw AgentChatSourceError.malformed }
                    return .init(rollback: count)
                case "turn_aborted":
                    return .init(turnID: turn, parts: [.issue(payload["reason"] as? String ?? "Turn was interrupted.")])
                case "task_complete",
                     "turn_complete":
                    if let error = payload["error"], !(error is NSNull) {
                        let message = (error as? [String: Any])?["message"] as? String ?? error as? String ?? "The native turn failed."
                        return .init(turnID: turn, parts: [.issue(message)])
                    }
                    return .init(turnID: turn)
                case "turn_started",
                     "task_started":
                    return .init(turnID: turn)
                case "item_completed":
                    guard let item = payload["item"] as? [String: Any], let id = item["id"] as? String else { return nil }
                    switch item["type"] as? String {
                    case "CommandExecution":
                        let command = item["command"] as? String ?? (item["parsed_cmd"] as? [[String: Any]])?.first?["cmd"] as? String ?? "(command)"
                        let text = AgentHandoffItem.commandExecutionText(command: command, exitCode: item["exit_code"] as? Int ?? item["exitCode"] as? Int, output: item["aggregated_output"] as? String ?? item["output"] as? String)
                        return .init(turnID: turn, parts: [.activity(id: id, text: text)])
                    case "FileChange":
                        let paths = (item["changes"] as? [[String: Any]])?.compactMap { $0["path"] as? String } ?? []
                        if !paths.isEmpty {
                            return .init(turnID: turn, parts: [.activity(id: id, text: AgentHandoffItem.fileChangeText(paths: paths))])
                        }
                    default: break
                    }
                default: break
                }
            default: break
            }
            return nil
        }
    }
}
