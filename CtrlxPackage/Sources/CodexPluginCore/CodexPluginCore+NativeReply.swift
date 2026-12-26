import CtrlxPluginProtocol
import Foundation

extension CodexPluginCore: AgentNativeReplyVerifying {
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
                let snapshot = CodexNativeReplyReader.scan(
                    conversationID: conversationID,
                    anchorTurnID: afterNativeTurnID,
                    path: transcriptPath,
                    agentName: distribution.displayName
                ),
                snapshot.foundAnchor,
                !snapshot.reusedTurnIDs.contains(afterNativeTurnID),
                let latestTurnID = snapshot.latestTurnID,
                !snapshot.reusedTurnIDs.contains(latestTurnID),
                let latest = snapshot.turns[latestTurnID],
                !latest.inProgress,
                !latest.hasTrailingActivityAfterCompletion,
                case let .succeeded(answer)? = latest.outcome,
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
                let snapshot = CodexNativeReplyReader.scan(
                    conversationID: conversationID,
                    anchorTurnID: nativeTurnID,
                    path: transcriptPath,
                    agentName: distribution.displayName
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
            let saved = savedReplyText.trimmingCharacters(in: .whitespacesAndNewlines)
            switch state.outcome {
            case let .interrupted(reason)?:
                return .superseded(interruptedReason: reason)
            case .failed?:
                return .superseded(interruptedReason: nil)
            case let .succeeded(answer)?:
                guard !state.hasTrailingActivityAfterCompletion else { return .unknown }
                let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !saved.isEmpty, !trimmed.isEmpty else { return .unknown }
                return trimmed == saved ? .intact : .superseded(interruptedReason: nil)
            case nil:
                if let latestTurnID = snapshot.latestTurnID, latestTurnID != nativeTurnID {
                    return .superseded(
                        interruptedReason: "This \(distribution.displayName) turn was continued by a later input before its final answer could be verified."
                    )
                }
                return .unknown
            }
        #else
            return .unknown
        #endif
    }
}

#if os(macOS)
    private enum CodexNativeReplyReader {
        struct TurnState {
            var outcome: AgentWorkflowTranscriptOutcome?
            var inProgress = true
            var hasTrailingActivityAfterCompletion = false
        }

        struct Snapshot {
            let foundAnchor: Bool
            let latestTurnID: String?
            let reusedTurnIDs: Set<String>
            let turns: [String: TurnState]
        }

        static func scan(
            conversationID: String,
            anchorTurnID: String,
            path: String,
            agentName: String
        ) -> Snapshot? {
            guard !conversationID.isEmpty, !anchorTurnID.isEmpty else { return nil }
            var sessionMatches = false
            var everMatchedSession = false
            var hasMismatchedSession = false
            var foundAnchor = false
            var activeTurnID: String?
            var latestTurnID: String?
            var seenTaskStartedTurnIDs: Set<String> = []
            var reusedTurnIDs: Set<String> = []
            var turns: [String: TurnState] = [:]

            let ok = AgentTranscriptLineReader.readStableJSONLines(at: path) { line in
                guard
                    let record = try JSONSerialization.jsonObject(with: line) as? [String: Any],
                    let recordType = record["type"] as? String else {
                    return false
                }
                let payload = record["payload"] as? [String: Any]
                if recordType == "session_meta" {
                    guard let id = payload?["id"] as? String, !id.isEmpty else { return false }
                    sessionMatches = id == conversationID
                    if sessionMatches {
                        everMatchedSession = true
                    } else {
                        hasMismatchedSession = true
                        activeTurnID = nil
                    }
                    return true
                }
                guard sessionMatches, let payload else { return true }
                if recordType == "turn_context" {
                    if let turnID = payload["turn_id"] as? String, !turnID.isEmpty {
                        activeTurnID = turnID
                        if let existing = turns[turnID] {
                            if !existing.inProgress || latestTurnID != turnID {
                                reusedTurnIDs.insert(turnID)
                                latestTurnID = turnID
                                turns[turnID] = TurnState()
                            }
                        } else {
                            latestTurnID = turnID
                            if turnID == anchorTurnID {
                                foundAnchor = true
                            }
                            turns[turnID] = TurnState()
                        }
                    }
                    return true
                }
                if recordType == "response_item" {
                    if
                        CodexWorkflowTranscript.isNativeResponseExecutionItem(payload),
                        let itemTurnID = payload["turn_id"] as? String ?? activeTurnID,
                        turns[itemTurnID]?.outcome != nil {
                        turns[itemTurnID]?.hasTrailingActivityAfterCompletion = true
                    }
                    return true
                }
                guard recordType == "event_msg", let eventType = payload["type"] as? String else {
                    return true
                }
                guard let eventTurnID = payload["turn_id"] as? String, !eventTurnID.isEmpty else {
                    return true
                }
                switch eventType {
                case "task_started",
                     "turn_started":
                    let alreadyStarted = !seenTaskStartedTurnIDs.insert(eventTurnID).inserted
                    let alreadyFinishedOrSuperseded = turns[eventTurnID].map { !$0.inProgress || latestTurnID != eventTurnID } ?? false
                    if alreadyStarted || alreadyFinishedOrSuperseded {
                        reusedTurnIDs.insert(eventTurnID)
                    }
                    activeTurnID = eventTurnID
                    latestTurnID = eventTurnID
                    if eventTurnID == anchorTurnID {
                        foundAnchor = true
                    }
                    turns[eventTurnID] = TurnState()
                case "task_complete",
                     "turn_complete":
                    if activeTurnID == eventTurnID {
                        activeTurnID = nil
                    }
                    var state = turns[eventTurnID] ?? TurnState()
                    state.outcome = CodexWorkflowTranscript.completionOutcome(from: payload, agentName: agentName)
                    state.inProgress = false
                    state.hasTrailingActivityAfterCompletion = false
                    turns[eventTurnID] = state
                case "turn_aborted":
                    if activeTurnID == eventTurnID {
                        activeTurnID = nil
                    }
                    var state = turns[eventTurnID] ?? TurnState()
                    state.outcome = .interrupted("The native \(agentName) turn was interrupted.")
                    state.inProgress = false
                    state.hasTrailingActivityAfterCompletion = false
                    turns[eventTurnID] = state
                case "item_started",
                     "exec_command_begin",
                     "patch_apply_begin",
                     "mcp_tool_call_begin",
                     "web_search_begin":
                    if turns[eventTurnID]?.outcome != nil {
                        turns[eventTurnID]?.hasTrailingActivityAfterCompletion = true
                    }
                default:
                    break
                }
                return true
            }
            guard ok, everMatchedSession, !hasMismatchedSession else { return nil }
            return Snapshot(foundAnchor: foundAnchor, latestTurnID: latestTurnID, reusedTurnIDs: reusedTurnIDs, turns: turns)
        }
    }
#endif
