import CtrlxPluginProtocol
import Foundation

extension ClaudeCodePluginCore: AgentNativeReplyVerifying {
    /// Keep ordinary chat native recovery semantics unchanged; only workflow
    /// operator review reads idle latest completed replies and background status.
    public func recoverNativeReply(
        conversationID _: String,
        nativeTurnID _: String,
        transcriptPath _: String
    ) async throws -> AgentWorkflowTranscriptOutcome? {
        nil
    }

    public func latestCompletedReply(
        conversationID: String,
        afterNativeTurnID: String,
        transcriptPath: String
    ) async throws -> AgentNativeLatestReply? {
        #if os(macOS)
            guard
                let snapshot = ClaudeNativeReplyReader.scan(
                    conversationID: conversationID,
                    anchorTurnID: afterNativeTurnID,
                    path: transcriptPath
                ),
                snapshot.foundAnchor,
                !snapshot.trailingSubmissionRejected,
                !snapshot.reusedTurnIDs.contains(afterNativeTurnID),
                let latestTurnID = snapshot.latestTurnID,
                !snapshot.reusedTurnIDs.contains(latestTurnID),
                let latest = snapshot.turns[latestTurnID],
                !latest.inProgress,
                !latest.failed,
                latest.interruptedReason == nil,
                let answer = latest.completedAnswer,
                !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return .init(
                turnID: latestTurnID,
                text: answer,
                isFollowUpTurn: latestTurnID != afterNativeTurnID
            )
        #else
            return nil
        #endif
    }

    public func backgroundReplyStatus(
        conversationID: String,
        nativeTurnID: String,
        transcriptPath: String,
        savedReplyText: String
    ) async throws -> AgentNativeBackgroundReplyStatus {
        #if os(macOS)
            guard
                let snapshot = ClaudeNativeReplyReader.scan(
                    conversationID: conversationID,
                    anchorTurnID: nativeTurnID,
                    path: transcriptPath
                ),
                snapshot.foundAnchor else {
                return .unknown
            }
            if snapshot.reusedTurnIDs.contains(nativeTurnID) {
                return .invalidated
            }
            guard let state = snapshot.turns[nativeTurnID] else {
                return .unknown
            }
            if let interrupted = state.interruptedReason {
                return .superseded(interruptedReason: interrupted)
            }
            if state.failed {
                return .superseded(interruptedReason: nil)
            }
            let saved = savedReplyText.trimmingCharacters(in: .whitespacesAndNewlines)
            if let answer = state.completedAnswer?.trimmingCharacters(in: .whitespacesAndNewlines), !answer.isEmpty {
                guard !saved.isEmpty else { return .unknown }
                return answer == saved ? .intact : .superseded(interruptedReason: nil)
            }
            if !saved.isEmpty, state.supersededAnswers.contains(saved) {
                return .superseded(interruptedReason: nil)
            }
            return .unknown
        #else
            return .unknown
        #endif
    }
}

#if os(macOS)
    private enum ClaudeNativeReplyReader {
        struct TurnState {
            var ancestors: Set<String>
            var messageID: String?
            var answer: [String] = []
            var isEndTurn = false
            var completedAnswer: String?
            var supersededAnswers: Set<String> = []
            var inProgress = true
            var failed = false
            var interruptedReason: String?
        }

        struct Snapshot {
            let foundAnchor: Bool
            let latestTurnID: String?
            let trailingSubmissionRejected: Bool
            let reusedTurnIDs: Set<String>
            let turns: [String: TurnState]
        }

        static func scan(
            conversationID: String,
            anchorTurnID: String,
            path: String
        ) -> Snapshot? {
            guard !conversationID.isEmpty, !anchorTurnID.isEmpty else { return nil }
            var foundAnchor = false
            var latestTurnID: String?
            var trailingSubmissionRejected = false
            var seenPromptTurnIDs: Set<String> = []
            var reusedTurnIDs: Set<String> = []
            var turns: [String: TurnState] = [:]
            var uuidToTurn: [String: String] = [:]

            let ok = AgentTranscriptLineReader.readStableJSONLines(at: path) { line in
                guard let record = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    return false
                }
                guard
                    record["sessionId"] as? String == conversationID,
                    record["isSidechain"] as? Bool == false,
                    let id = record["uuid"] as? String, !id.isEmpty,
                    let type = record["type"] as? String else {
                    return true
                }
                if ClaudeWorkflowTranscript.isHookRejectedSubmission(record, conversationID: conversationID) {
                    trailingSubmissionRejected = true
                    return true
                }
                if let promptID = ClaudeWorkflowTranscript.humanSubmissionTurnID(in: record, conversationID: conversationID), !promptID.isEmpty {
                    if !seenPromptTurnIDs.insert(promptID).inserted {
                        reusedTurnIDs.insert(promptID)
                    }
                    if let parent = record["parentUuid"] as? String, let parentTurn = uuidToTurn[parent], parentTurn != promptID {
                        if turns[parentTurn]?.completedAnswer == nil {
                            turns[parentTurn]?.interruptedReason = "A different user prompt interrupted this workflow turn."
                            turns[parentTurn]?.inProgress = false
                        }
                    }
                    turns[promptID] = TurnState(ancestors: [id])
                    uuidToTurn[id] = promptID
                    latestTurnID = promptID
                    trailingSubmissionRejected = false
                    if promptID == anchorTurnID {
                        foundAnchor = true
                    }
                    return true
                }
                guard
                    let parent = record["parentUuid"] as? String,
                    let ownerTurnID = uuidToTurn[parent],
                    var state = turns[ownerTurnID] else {
                    return true
                }
                guard state.ancestors.insert(id).inserted else { return true }
                guard state.ancestors.count <= 100_000 else { return false }
                uuidToTurn[id] = ownerTurnID

                if type == "user" {
                    if let prev = state.completedAnswer?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
                        state.supersededAnswers.insert(prev)
                    }
                    state.completedAnswer = nil
                    state.messageID = nil
                    state.answer = []
                    state.isEndTurn = false
                    state.inProgress = true
                    state.failed = false
                } else if type == "assistant", let message = record["message"] as? [String: Any] {
                    if let prev = state.completedAnswer?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
                        state.supersededAnswers.insert(prev)
                    }
                    state.completedAnswer = nil
                    state.inProgress = true
                    guard let nextMessageID = message["id"] as? String else {
                        turns[ownerTurnID] = state
                        return true
                    }
                    if nextMessageID != state.messageID {
                        state.messageID = nextMessageID
                        state.answer = []
                    }
                    let stopReason = message["stop_reason"] as? String
                    let isApiError = record["isApiErrorMessage"] as? Bool == true
                    if isApiError {
                        state.failed = true
                    }
                    let blocks = message["content"] as? [[String: Any]] ?? []
                    var hasToolUse = false
                    for block in blocks {
                        switch block["type"] as? String {
                        case "text":
                            if let text = block["text"] as? String {
                                state.answer.append(text)
                            }
                        case "tool_use":
                            hasToolUse = true
                        default:
                            break
                        }
                    }
                    state.isEndTurn = stopReason == "end_turn" && !isApiError && !hasToolUse
                } else if type == "system", record["subtype"] as? String == "stop_hook_summary" {
                    if let prev = state.completedAnswer?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
                        state.supersededAnswers.insert(prev)
                    }
                    state.completedAnswer = nil
                    if state.isEndTurn, ClaudeWorkflowTranscript.isUnblockedStopHookSummary(record) {
                        state.completedAnswer = state.answer.joined(separator: "\n")
                        state.inProgress = false
                        state.failed = false
                    }
                }
                turns[ownerTurnID] = state
                return true
            }
            guard ok else { return nil }
            return Snapshot(
                foundAnchor: foundAnchor,
                latestTurnID: latestTurnID,
                trailingSubmissionRejected: trailingSubmissionRejected,
                reusedTurnIDs: reusedTurnIDs,
                turns: turns
            )
        }
    }
#endif
