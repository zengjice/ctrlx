import CtrlxCommon
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxFeature

@MainActor
@Suite("SessionDetailService Tests")
struct SessionDetailServiceTests {
    // MARK: - Helpers

    /// Push a session state (the plugin-path replacement for hook events) so a
    /// pane registers an `AgentSession` in the store.
    private func pushState(
        _ store: RoomStore,
        pairId: String,
        sessionId: String,
        state: AgentState
    ) {
        store.handleAgentStatus(AgentSessionStatusMessage(
            pairId: pairId,
            sessionId: sessionId,
            pluginId: "claude-code",
            state: state,
            timestamp: Date()
        ))
    }

    /// A connect snapshot carrying the given panes, each with an `AgentState`.
    /// The open response form rides `AgentSession.state`, so a form present here
    /// is delivered to a connecting viewer for free.
    private func snapshot(pairId: String, panes: [String: AgentState]) -> SessionStateMessage {
        var paneStates: [String: PaneState] = [:]
        for (paneId, state) in panes {
            paneStates[paneId] = PaneState(
                paneId: paneId,
                agentSession: AgentSession(paneId: paneId, pluginID: "claude-code", state: state)
            )
        }
        return SessionStateMessage(pairId: pairId, paneStates: paneStates)
    }

    /// The open form retained for a pane in the store, if any.
    private func openForm(
        _ store: RoomStore,
        sessionId: String,
        hostId: String
    ) -> (request: AgentResponseRequest, requestID: String)? {
        store.session(for: sessionId, hostId: hostId)?.state.openForm
    }

    private func waitUntil(
        timeout: Duration = .seconds(1),
        _ condition: () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() {
                return true
            }
            await Task.yield()
        }
        return condition()
    }

    private func askUserQuestion() -> AskUserQuestionRequest {
        AskUserQuestionRequest(questions: [
            .init(
                id: "q1",
                question: "Which?",
                header: "Pick",
                options: [.init(id: "a", label: "A", description: "first")],
                multiSelect: false
            ),
        ])
    }

    // MARK: - Initialization Tests

    @Test("Service initializes with correct pane ID")
    func serviceInitializesWithPaneId() {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()
        let service = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )

        #expect(service.paneId == "%1")
        #expect(service.session == nil) // No session in store yet
        #expect(service.isPaneActive == false)
        #expect(service.isHostConnected == false)
    }

    @Test("Service finds existing session in store")
    func serviceFindsExistingSession() {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()

        pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .working)

        let service = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )

        #expect(service.session != nil)
        #expect(service.session?.paneId == "%1")
    }

    // MARK: - Response State Tests

    @Test("Reply composer trims text and settles before Enter")
    func replyComposerBuildsSettledSubmission() {
        #expect(SessionDetailService.replyAfterStopKeystrokes(for: "  keep going  ") == [
            .text("keep going"), .delay(200), .enter,
        ])
    }

    @Test("Empty reply composer input sends Escape")
    func emptyReplyComposerInterrupts() {
        #expect(SessionDetailService.replyAfterStopKeystrokes(for: " \n ") == [.escape])
    }

    @Test("Reply draft clears only after the current command succeeds")
    func replyDraftFollowsCommandResult() {
        let request = AgentResponseRequest.replyAfterStop(.init(title: "Reply"))
        let submitted = ResponseState(request: request, pluginID: "codex", requestID: "reply")
        let replacement = ResponseState(request: request, pluginID: "codex", requestID: "reply")

        submitted.replyDraft = "retry me"
        SessionDetailService.finishReplySubmission(
            succeeded: false,
            submittedState: submitted,
            submittedDraft: "retry me",
            currentState: submitted
        )
        #expect(submitted.replyDraft == "retry me")

        SessionDetailService.finishReplySubmission(
            succeeded: true,
            submittedState: submitted,
            submittedDraft: "retry me",
            currentState: replacement
        )
        #expect(submitted.replyDraft == "retry me")

        SessionDetailService.finishReplySubmission(
            succeeded: true,
            submittedState: submitted,
            submittedDraft: "earlier text",
            currentState: submitted
        )
        #expect(submitted.replyDraft == "retry me")

        SessionDetailService.finishReplySubmission(
            succeeded: true,
            submittedState: submitted,
            submittedDraft: "retry me",
            currentState: submitted
        )
        #expect(submitted.replyDraft.isEmpty)
    }

    @Test("Response state is nil when no response form is open")
    func responseStateNilWhenNoOpenRequest() {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()

        let service = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )

        #expect(service.responseState == nil)
    }

    @Test("Response state is created for an awaiting (blocking) state")
    func responseStateCreatedForOpenRequest() {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()

        pushState(
            roomStore,
            pairId: "test-pair",
            sessionId: "%1",
            state: .awaitingPermission(
                PermissionRequest(title: "Bash", description: "ls"),
                requestID: "%1:PermissionRequest"
            )
        )

        let service = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )

        // Response state is updated during init via withObservationTracking.
        #expect(service.responseState != nil)
        #expect(service.responseState?.requestID == "%1:PermissionRequest")
    }

    @Test("A stopped (doneWorking) session offers a reply box carrying the summary")
    func responseStateOffersReplyBoxWhenDone() {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()

        pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .doneWorking(summary: "All done."))

        let service = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )

        guard case let .replyAfterStop(reply)? = service.responseState?.request else {
            Issue.record("expected a replyAfterStop form for doneWorking")
            return
        }
        #expect(reply.summary == "All done.")
    }

    @Test("An idle session offers an empty reply box")
    func responseStateOffersReplyBoxWhenIdle() {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()

        pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .idle)

        let service = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )

        guard case let .replyAfterStop(reply)? = service.responseState?.request else {
            Issue.record("expected a replyAfterStop form for idle")
            return
        }
        #expect(reply.summary == nil)
    }

    @Test("A working session shows no reply box")
    func responseStateNilWhenWorking() {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()

        pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .working)

        let service = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )

        #expect(service.responseState == nil)
    }

    @Test("A real working transition clears the prior reply draft")
    func workingTransitionClearsReplyDraft() async {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()
        var persistedDrafts: [String] = []

        pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .doneWorking(summary: nil))
        let service = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient,
            onDraftChange: { _, text in persistedDrafts.append(text) }
        )
        let priorState = service.responseState
        let priorViewIdentity = priorState?.viewIdentity
        priorState?.replyDraft = "continue"
        // Let the service's observation task register before mutating the store.
        await Task.yield()

        pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .working)
        #expect(await waitUntil { service.responseState == nil })
        #expect(priorState?.replyDraft == "")
        #expect(persistedDrafts == ["continue"])
        await Task.yield()

        pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .idle)
        #expect(await waitUntil { service.responseState != nil })
        #expect(service.responseState !== priorState)
        #expect(service.responseState?.viewIdentity != priorViewIdentity)
        #expect(service.responseState?.replyDraft == "")
    }

    // MARK: - Summary Persistence Tests (Issue #707)

    @Test("The last-turn summary survives the handled-flip and a re-entry")
    func summarySurvivesReentryAfterHandled() {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()

        // A turn finishes with a message.
        pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .doneWorking(summary: "All done."))

        // Viewing the session marks it handled: doneWorking → idle, which drops
        // the summary from the live state.
        roomStore.markRoomHandled(paneId: "%1", hostId: "test-pair")
        #expect(roomStore.session(for: "%1", hostId: "test-pair")?.state == .idle)

        // Navigating away and back builds a fresh service against the idle state.
        let service = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )

        guard case let .replyAfterStop(reply)? = service.responseState?.request else {
            Issue.record("expected a replyAfterStop form after re-entry")
            return
        }
        // The summary is restored from the durable cache, not the (idle) state.
        #expect(reply.summary == "All done.")
    }

    @Test("A new turn (working) clears the cached summary so no stale text resurfaces")
    func newTurnClearsCachedSummary() {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()

        pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .doneWorking(summary: "Old."))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Old.")

        // The user sends a new prompt → working → the cache is cleared.
        pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .working)
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)

        // A subsequent stop with no message must not resurface the old summary.
        pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .idle)
        let service = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        guard case let .replyAfterStop(reply)? = service.responseState?.request else {
            Issue.record("expected a replyAfterStop form for idle")
            return
        }
        #expect(reply.summary == nil)
    }

    @Test("A message-less stop clears the cached summary from the prior turn")
    func messagelessStopClearsCachedSummary() {
        let roomStore = RoomStore()

        pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .doneWorking(summary: "Old."))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Old.")

        // A second stop lands with no message and no intervening `.working`
        // (the translators can emit a nil summary). The prior turn's summary
        // must not be misattributed to this stop.
        pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .doneWorking(summary: nil))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
    }

    @Test("A fresh reconnect falls back to the recap summary when the cache is empty")
    func reconnectFallsBackToRecapSummary() {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()

        // A reconnect snapshot: the session is already idle (handled before this
        // viewer connected, so no doneWorking ever populated the cache), but the
        // host stamped an end-of-turn recap carrying the last message.
        let pane = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "claude-code", state: .idle),
            recap: SessionRecap(tokensUsed: 1_000, summary: "Recovered summary.")
        )
        roomStore.handleStateUpdate(
            SessionStateMessage(pairId: "test-pair", paneStates: ["%1": pane])
        )
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)

        let service = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )

        guard case let .replyAfterStop(reply)? = service.responseState?.request else {
            Issue.record("expected a replyAfterStop form on reconnect")
            return
        }
        #expect(reply.summary == "Recovered summary.")
    }

    @Test("A doneWorking snapshot populates the cache so re-entry keeps the summary")
    func snapshotPopulatesSummaryCache() {
        let roomStore = RoomStore()

        roomStore.handleStateUpdate(snapshot(
            pairId: "test-pair",
            panes: ["%1": .doneWorking(summary: "Snapshot summary.")]
        ))

        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Snapshot summary.")

        // The next snapshot shows the session already handled (idle) — the cache
        // keeps the summary rather than dropping it on the flip.
        roomStore.handleStateUpdate(snapshot(pairId: "test-pair", panes: ["%1": .idle]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Snapshot summary.")
    }

    @Test("Ending the session drops the cached summary")
    func sessionEndClearsCachedSummary() {
        let roomStore = RoomStore()

        pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .doneWorking(summary: "Done."))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Done.")

        // The session ends: the pane survives but carries no agent session.
        let endedPane = PaneState(paneId: "%1", agentSession: nil)
        roomStore.handleStateUpdate(
            SessionStateMessage(pairId: "test-pair", paneStates: ["%1": endedPane])
        )
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
    }

    @Test("Locally handled completion status pair preserves replyAfterStop summary and clears on messageless stop")
    func locallyHandledCompletionPairPreservesReplySummaryAndClearsOnMessagelessStop() throws {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // Host marks completion handled while Mac is foreground-visible, sending
        // `.doneWorking(summary)` followed by `.idle` carrying `conversationID`.
        pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .working)
        for wireState in [AgentState.doneWorking(summary: "All done."), .idle] {
            let encoded = try encoder.encode(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: wireState,
                timestamp: Date(),
                conversationID: "session-A"
            ))
            let decoded = try decoder.decode(AgentSessionStatusMessage.self, from: encoded)
            roomStore.handleAgentStatus(decoded)
        }
        let idlePane = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle),
            claudeSessionID: "session-A"
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": idlePane]))

        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        let service = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        guard case let .replyAfterStop(reply)? = service.responseState?.request else {
            Issue.record("expected replyAfterStop form after locally handled completion")
            return
        }
        #expect(reply.summary == "All done.")

        // Consecutive messageless Stop (no intervening `.working`) clears the cache.
        for wireState in [AgentState.doneWorking(summary: nil), .idle] {
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: wireState,
                timestamp: Date(),
                conversationID: "session-A"
            ))
        }
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": idlePane]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        let clearedService = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        guard case let .replyAfterStop(clearedReply)? = clearedService.responseState?.request else {
            Issue.record("expected replyAfterStop form for idle pane")
            return
        }
        #expect(clearedReply.summary == nil)
    }

    @Test("Switching conversation, process runtime, or plugin on the same physical pane clears cached summary")
    func switchingConversationOnSamePaneClearsCachedSummary() {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())

        // Initial discovery (`claudeSessionID: nil → session-A`) deterministically binds
        // and preserves the summary when a 3.1.51+ Host finishes a turn before discovering
        // the native conversation ID.
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "A only"),
            timestamp: Date()
        ))
        let paneAIdle = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
            claudeSessionID: "session-A",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneAIdle]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "A only")

        // Same conversation staying idle preserves the cached summary.
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneAIdle]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "A only")

        // Same pane and same process switching to conversation B via SessionStart (.idle)
        // must clear conversation A's cached summary even with snapshot-only updates.
        let paneBIdle = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
            claudeSessionID: "session-B",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneBIdle]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        let serviceB = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        guard case let .replyAfterStop(replyB)? = serviceB.responseState?.request else {
            Issue.record("expected replyAfterStop form for new idle conversation")
            return
        }
        #expect(replyB.summary == nil)

        // Exact `completionTurn` match binds a `conversationID == nil` completion to the
        // switched conversation and clears on a subsequent switch without that turn.
        let turnC = PluginWorkflowTurn(nativeTurnID: "turn-C", transcriptPath: "/tmp/turn-c.jsonl")
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "C turn-bound"),
            timestamp: Date(),
            completionTurn: turnC,
            conversationID: nil
        ))
        let paneCIdle = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1", completionTurn: turnC),
            claudeSessionID: "session-C",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneCIdle]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "C turn-bound")

        let paneDIdle = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
            claudeSessionID: "session-D",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneDIdle]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)

        // Process incarnation change on the same pane also invalidates cached summary.
        let paneBDone = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .doneWorking(summary: "B reply"), processRuntimeID: "runtime-1"),
            claudeSessionID: "session-B",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneBDone]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "B reply")

        let paneRestarted = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-2"),
            claudeSessionID: "session-B",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneRestarted]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)

        // Plugin switch on incremental `.idle` also clears the previous plugin's summary.
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "Codex reply"),
            timestamp: Date(),
            conversationID: "session-B"
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Codex reply")
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "claude-code",
            state: .idle,
            timestamp: Date()
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
    }

    @Test("New conversation completion ahead of in-flight old snapshot and first new snapshot keeps new summary")
    func newConversationCompletionSurvivesInFlightOldAndFirstNewSnapshot() throws {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())

        // Pane initially holds conversation B (idle).
        let paneBIdle = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
            claudeSessionID: "session-B",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneBIdle]))

        // Path 1: Conversation C starts, finishes with "C only", and Mac auto-acknowledges
        // while an in-flight snapshot for B is still in transit.
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .working,
            timestamp: Date(),
            conversationID: "session-C"
        ))
        for wireState in [AgentState.doneWorking(summary: "C only"), .idle] {
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: wireState,
                timestamp: Date(),
                conversationID: "session-C"
            ))
        }
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "C only")

        // Stale in-flight snapshot for B arrives (even if B was working or idle),
        // followed by C's first snapshot carrying `claudeSessionID == session-C` and `.idle`.
        let paneBInFlightWorking = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .working, processRuntimeID: "runtime-1"),
            claudeSessionID: "session-B",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneBInFlightWorking]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "C only")

        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneBIdle]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "C only")

        let paneCIdle = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
            claudeSessionID: "session-C",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneCIdle]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "C only")
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)

        let reopenedC = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        guard case let .replyAfterStop(replyC)? = reopenedC.responseState?.request else {
            Issue.record("expected replyAfterStop form after reopening C")
            return
        }
        #expect(replyC.summary == "C only")

        // Path 2: Verified conversation D first appears directly with completion + auto-idle,
        // followed by D's first `.idle` snapshot (no delayed in-flight snapshot).
        for wireState in [AgentState.doneWorking(summary: "D direct"), .idle] {
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: wireState,
                timestamp: Date(),
                conversationID: "session-D"
            ))
        }
        let paneDIdle = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
            claudeSessionID: "session-D",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneDIdle]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "D direct")
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)

        let reopenedD = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        guard case let .replyAfterStop(replyD)? = reopenedD.responseState?.request else {
            Issue.record("expected replyAfterStop form after reopening D")
            return
        }
        #expect(replyD.summary == "D direct")

        // Path 3: New process incarnation + new plugin (`runtime-2`, `claude-code`, `session-E`)
        // finishes ahead of its first snapshot (even with a stale old-plugin snapshot in flight).
        for wireState in [AgentState.doneWorking(summary: "Claude direct"), .idle] {
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "claude-code",
                state: wireState,
                timestamp: Date(),
                conversationID: "session-E"
            ))
        }
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneDIdle]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Claude direct")

        let paneEIdle = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "claude-code", state: .idle, processRuntimeID: "runtime-2"),
            claudeSessionID: "session-E",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneEIdle]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Claude direct")

        // Clearing `claudeSessionID` back to `nil` invalidates a legacy (nil-conversationID) cached summary.
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "claude-code",
            state: .doneWorking(summary: "Legacy E"),
            timestamp: Date()
        ))
        let paneNoConversation = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "claude-code", state: .idle, processRuntimeID: "runtime-2"),
            claudeSessionID: nil,
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneNoConversation]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)

        // Status JSON omitting optional `conversationID` decodes cleanly as nil.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let optionalJSON = Data(#"{"pairId":"test-pair","sessionId":"%1","pluginId":"codex","state":{"idle":{}},"timestamp":"2026-12-22T00:00:00Z"}"#.utf8)
        let decoded = try decoder.decode(AgentSessionStatusMessage.self, from: optionalJSON)
        #expect(decoded.conversationID == nil)
    }

    @Test("First full snapshot on a different conversation clears an earlier incremental summary without poisoning follow-up snapshots")
    func firstFullSnapshotOnDifferentConversationClearsEarlierIncrementalSummary() {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())

        // No full snapshot has arrived for `%1` yet; an incremental completion for
        // `session-A` arrives first (leaving `paneStates[key].claudeSessionID == nil`).
        for wireState in [AgentState.doneWorking(summary: "A only"), .idle] {
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: wireState,
                timestamp: Date(),
                conversationID: "session-A"
            ))
        }
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "A only")

        // The Host coalesces snapshots and the first full snapshot arrives already on `session-B`.
        let paneBIdle = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
            claudeSessionID: "session-B",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneBIdle]))
        #expect(roomStore.paneState(for: "%1", hostId: "test-pair")?.claudeSessionID == "session-B")
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)

        let serviceB = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        if case let .replyAfterStop(replyB)? = serviceB.responseState?.request {
            #expect(replyB.summary == nil)
        } else {
            Issue.record("expected empty replyAfterStop on session-B")
        }

        // Subsequent snapshots for `session-B` must apply normally and never be treated as stale.
        var workingB = AgentSession(paneId: "%1", pluginID: "codex", state: .working, processRuntimeID: "runtime-1")
        workingB.pendingQuestionIDs = ["q1"]
        let paneBWorking = PaneState(
            paneId: "%1",
            agentSession: workingB,
            claudeSessionID: "session-B",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneBWorking]))
        #expect(roomStore.session(for: "%1", hostId: "test-pair")?.state == .working)
        #expect(roomStore.session(for: "%1", hostId: "test-pair")?.pendingQuestionIDs == ["q1"])

        let paneBDone = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .doneWorking(summary: "B reply"), processRuntimeID: "runtime-1"),
            claudeSessionID: "session-B",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneBDone]))
        #expect(roomStore.session(for: "%1", hostId: "test-pair")?.state == .doneWorking(summary: "B reply"))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "B reply")
    }

    @Test("Same-second consecutive completions converge to read via snapshot and do not leak across silent switches")
    func sameSecondConsecutiveCompletionsConvergeToReadAndClearOnSwitch() async {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())

        func makePane(conversation: String, state: AgentState, activity: TimeInterval?) -> PaneState {
            PaneState(
                paneId: "%1",
                agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: state, processRuntimeID: "runtime-1"),
                lastAgentActivityAt: activity.map { Date(timeIntervalSince1970: $0) },
                claudeSessionID: conversation,
                workspaceIdentity: workspace
            )
        }

        let t0: TimeInterval = 1_797_920_108
        let convA = "A"
        let convB = "B"

        // First completion on A read via idle snapshot at t0.
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .working,
            timestamp: Date(timeIntervalSince1970: t0 - 1),
            conversationID: convA
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "A", state: .working, activity: t0 - 1)]
        ))
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "first"),
            timestamp: Date(timeIntervalSince1970: t0),
            conversationID: convA
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "A", state: .idle, activity: t0)]
        ))
        let liveService = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "first")

        // Second consecutive completion on A in the EXACT SAME SECOND t0 (no `.working`),
        // read conveyed only by `.idle` snapshot at t0 (e.g. legacy Host or Mac activating).
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "second"),
            timestamp: Date(timeIntervalSince1970: t0),
            conversationID: convA
        ))
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 1)
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "A", state: .idle, activity: t0)]
        ))
        #expect(roomStore.session(for: "%1", hostId: "test-pair")?.state == .idle)
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "second")

        // Immediate refresh and later-second refresh must keep pendingSessionCount == 0.
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "A", state: .idle, activity: t0)]
        ))
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)

        // Switching to idle B via SessionStart(`.idle`) keeps pendingSessionCount == 0
        // and clears A's "second" summary on both legacy and modern Hosts.
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .idle,
            timestamp: Date(timeIntervalSince1970: t0 + 1),
            conversationID: convB
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "B", state: .idle, activity: t0)]
        ))
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == nil
        })
        let reopenedB = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        if case let .replyAfterStop(replyB)? = reopenedB.responseState?.request {
            #expect(replyB.summary == nil)
        } else {
            Issue.record("expected empty replyAfterStop on B after silent switch")
        }

        // Control: even with NO intermediate refresh between a same-second second read
        // snapshot and SessionStart(`.idle`) for conversation C, read state stays 0 and
        // "b-second" clears.
        let tNoRefresh = t0 + 1
        let convC = "C"
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "b-first"),
            timestamp: Date(timeIntervalSince1970: tNoRefresh),
            conversationID: convB
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "B", state: .idle, activity: tNoRefresh)]
        ))
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "b-second"),
            timestamp: Date(timeIntervalSince1970: tNoRefresh),
            conversationID: convB
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "B", state: .idle, activity: tNoRefresh)]
        ))
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "b-second")

        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .idle,
            timestamp: Date(timeIntervalSince1970: tNoRefresh + 1),
            conversationID: convC
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "C", state: .idle, activity: tNoRefresh)]
        ))
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == nil
        })

        // Consecutive empty completion in the same second also converges pendingSessionCount to 0.
        let tEmpty = tNoRefresh + 2
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "third"),
            timestamp: Date(timeIntervalSince1970: tEmpty),
            conversationID: convB
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "B", state: .idle, activity: tEmpty)]
        ))
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: nil),
            timestamp: Date(timeIntervalSince1970: tEmpty),
            conversationID: convB
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "B", state: .idle, activity: tEmpty)]
        ))
        #expect(roomStore.session(for: "%1", hostId: "test-pair")?.state == .idle)
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)

        // Control: older Host omitting `lastAgentActivityAt` (nil) also accepts `.idle` read snapshots.
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "B", state: .idle, activity: nil)]
        ))
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "no-activity"),
            timestamp: Date(timeIntervalSince1970: tEmpty + 1),
            conversationID: convB
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "B", state: .idle, activity: nil)]
        ))
        #expect(roomStore.session(for: "%1", hostId: "test-pair")?.state == .idle)
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "no-activity")

        // Control: hidden unread completion remains pending (1) until a real `.idle` read arrives.
        let tHidden = tEmpty + 2
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "hidden"),
            timestamp: Date(timeIntervalSince1970: tHidden),
            conversationID: convB
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "B", state: .doneWorking(summary: "hidden"), activity: tHidden)]
        ))
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 1)
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "B", state: .idle, activity: tHidden)]
        ))
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "hidden")
    }

    @Test("Same-second consecutive working updates do not mask pending or resolved Codex question snapshots")
    func sameSecondWorkingUpdatesPreservePendingAndResolvedQuestions() {
        let roomStore = RoomStore()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())

        func makePane(state: AgentState, activity: TimeInterval, questions: [String]? = nil) -> PaneState {
            var session = AgentSession(paneId: "%1", pluginID: "codex", state: state, processRuntimeID: "runtime-1")
            session.pendingQuestionIDs = questions
            return PaneState(
                paneId: "%1",
                agentSession: session,
                lastAgentActivityAt: Date(timeIntervalSince1970: activity),
                claudeSessionID: "A",
                workspaceIdentity: workspace
            )
        }

        let convID = "A"
        let t0: TimeInterval = 1_797_926_945

        // Two ordinary `.working` tool calls in the same second `t0`.
        for _ in 0..<2 {
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date(timeIntervalSince1970: t0),
                conversationID: convID
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(state: .working, activity: t0)]
            ))
        }
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)

        // Codex emits `request_user_input` (snapshot-only `pendingQuestionIDs`, same
        // `.working` state and unchanged `lastAgentActivityAt == t0`), plus two refreshes.
        for _ in 0..<3 {
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(state: .working, activity: t0, questions: ["q1"])]
            ))
            #expect(roomStore.session(for: "%1", hostId: "test-pair")?.pendingQuestionIDs == ["q1"])
            #expect(Array(roomStore.paneStates.values).pendingSessionCount == 1)
        }

        // Two same-second `.working` updates while `q1` is pending, followed by
        // `reconcileResolvedQuestions` clearing `q1` (same `.working` state and `t1`).
        let t1 = t0 + 2
        for _ in 0..<2 {
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date(timeIntervalSince1970: t1),
                conversationID: convID
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(state: .working, activity: t1, questions: ["q1"])]
            ))
        }
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 1)

        for _ in 0..<2 {
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(state: .working, activity: t1, questions: nil)]
            ))
            #expect(roomStore.session(for: "%1", hostId: "test-pair")?.pendingQuestionIDs == nil)
            #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        }

        // Starting a new turn (`.working`) after `.doneWorking` clears the cached summary
        // (Host-side `statusGeneration` discards any pre-completion `.working` snapshots).
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "Finished"),
            timestamp: Date(timeIntervalSince1970: t1),
            conversationID: convID
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Finished")
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .working,
            timestamp: Date(timeIntervalSince1970: t1),
            conversationID: convID
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(state: .working, activity: t1, questions: nil)]
        ))
        #expect(roomStore.session(for: "%1", hostId: "test-pair")?.state == .working)
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
    }

    @Test("Reused SessionDetailService updates live replyAfterStop summary on conversation switch and consecutive stops while preserving draft on ordinary reads")
    func reusedServiceSyncsLiveReplySummaryAndPreservesDraftOnRead() async {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())

        let paneADone = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .doneWorking(summary: "A only"), processRuntimeID: "runtime-1"),
            claudeSessionID: "session-A",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneADone]))

        let service = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        let originalState = service.responseState
        let originalViewIdentity = originalState?.viewIdentity
        originalState?.replyDraft = "keep this draft"
        originalState?.isSummaryExpanded = true
        await Task.yield()

        // Ordinary same-turn read (`doneWorking → idle`) keeps the exact same
        // ResponseState instance, viewIdentity, draft text, and expanded state.
        let paneAIdle = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
            claudeSessionID: "session-A",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneAIdle]))
        await Task.yield()
        #expect(service.responseState === originalState)
        #expect(service.responseState?.viewIdentity == originalViewIdentity)
        #expect(service.responseState?.replyDraft == "keep this draft")
        #expect(service.responseState?.isSummaryExpanded == true)
        if case let .replyAfterStop(reply)? = service.responseState?.request {
            #expect(reply.summary == "A only")
        } else {
            Issue.record("expected replyAfterStop after ordinary read")
        }

        // Switching to idle conversation B on the same pane clears the live box's
        // old summary without reconstructing SessionDetailService.
        let paneBIdle = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
            claudeSessionID: "session-B",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneBIdle]))
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = service.responseState?.request else { return false }
            return reply.summary == nil
        })
        #expect(service.responseState?.isSummaryExpanded == false)

        // Show "B only", then send a consecutive messageless completion (no `.working`)
        // followed by `.idle`; the live reused box must clear "B only".
        for wireState in [AgentState.doneWorking(summary: "B only"), .idle] {
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: wireState,
                timestamp: Date(),
                conversationID: "session-B"
            ))
        }
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = service.responseState?.request else { return false }
            return reply.summary == "B only"
        })

        // Even if the pane previously held a telemetry recap, a consecutive
        // messageless completion clears both the cached summary and stale recap.
        let paneBWithRecap = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
            claudeSessionID: "session-B",
            recap: SessionRecap(tokensUsed: 1_000, summary: "B recap"),
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneBWithRecap]))
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = service.responseState?.request else { return false }
            return reply.summary == "B only"
        })

        for wireState in [AgentState.doneWorking(summary: nil), .idle] {
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: wireState,
                timestamp: Date(),
                conversationID: "session-B"
            ))
        }
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = service.responseState?.request else { return false }
            return reply.summary == nil
        })

        // Consecutive completion with a new summary updates the live box immediately.
        for wireState in [AgentState.doneWorking(summary: "B2"), .idle] {
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: wireState,
                timestamp: Date(),
                conversationID: "session-B"
            ))
        }
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = service.responseState?.request else { return false }
            return reply.summary == "B2"
        })
    }

    // MARK: - Snapshot Catch-Up Tests (offline-then-connect)

    @Test("A form that opened while offline renders from the connect snapshot")
    func snapshotSeedsOpenFormOnConnect() {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()

        // The app was NOT running when the question arrived. Its only knowledge
        // is the snapshot fetched on connect — and the form rides the pane's
        // AgentSession.state, so the snapshot carries it.
        roomStore.handleStateUpdate(snapshot(
            pairId: "test-pair",
            panes: ["%1": .awaitingReplies(askUserQuestion(), requestID: "%1:AskUserQuestion")]
        ))

        let service = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )

        #expect(service.responseState != nil)
        #expect(service.responseState?.requestID == "%1:AskUserQuestion")
    }

    @Test("A snapshot whose pane has advanced clears a stale form")
    func snapshotClearsStaleFormWhenStateAdvances() {
        let roomStore = RoomStore()

        // A form is open locally (seen live before a brief disconnect)...
        pushState(
            roomStore,
            pairId: "test-pair",
            sessionId: "%1",
            state: .awaitingPermission(
                PermissionRequest(title: "Bash", description: "ls"),
                requestID: "%1:PermissionRequest"
            )
        )
        #expect(openForm(roomStore, sessionId: "%1", hostId: "test-pair") != nil)

        // ...but the reconnect snapshot shows the agent has moved on → no form.
        roomStore.handleStateUpdate(snapshot(pairId: "test-pair", panes: ["%1": .working]))

        #expect(openForm(roomStore, sessionId: "%1", hostId: "test-pair") == nil)
    }

    @Test("Snapshot reconcile is scoped to the snapshot's host")
    func snapshotReconcileIsHostScoped() {
        let roomStore = RoomStore()

        // host-b has a live form open.
        pushState(
            roomStore,
            pairId: "host-b",
            sessionId: "%1",
            state: .awaitingPermission(
                PermissionRequest(title: "Bash", description: "ls"),
                requestID: "host-b:r1"
            )
        )

        // host-a sends a snapshot — it must not touch host-b's form.
        roomStore.handleStateUpdate(snapshot(pairId: "host-a", panes: [:]))

        #expect(openForm(roomStore, sessionId: "%1", hostId: "host-b") != nil)
    }

    // MARK: - Cross-Host Pane Isolation Tests

    @Test("Same paneId from two hosts produces two distinct sessions")
    func samePaneIdAcrossHostsDoesNotCollide() {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()

        // Two hosts emit state for the same tmux pane id (`%0`).
        pushState(roomStore, pairId: "host-a", sessionId: "%0", state: .working)
        pushState(roomStore, pairId: "host-b", sessionId: "%0", state: .doneWorking(summary: nil))

        // Store keeps both panes separately rather than collapsing them.
        #expect(roomStore.paneStates.count == 2)

        // A SessionDetailService scoped to host-a does not pick up host-b's session.
        let serviceA = SessionDetailService(
            paneId: "%0",
            hostId: "host-a",
            roomStore: roomStore,
            relayClient: relayClient
        )
        let serviceB = SessionDetailService(
            paneId: "%0",
            hostId: "host-b",
            roomStore: roomStore,
            relayClient: relayClient
        )

        #expect(serviceA.session?.isWorking == true)
        #expect(serviceA.session?.needsAttention == false)
        #expect(serviceB.session?.isWorking == false)
        #expect(serviceB.session?.needsAttention == true)
    }

    // MARK: - Mac Connection Status Tests

    @Test("Mac connection status reflects relay client state")
    func macConnectionStatusReflectsViewerRelayClient() {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()

        let service = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )

        #expect(service.isHostConnected == false)
    }

    // MARK: - Response Persistence Tests (Issue #31)
    // These tests use RoomStore.response(forRequestID:) / setResponse(_:forRequestID:)
    // which are only available on iOS.

    #if os(iOS)
        private func openPermission(_ store: RoomStore, requestId: String) {
            pushState(
                store,
                pairId: "test-pair",
                sessionId: "%1",
                state: .awaitingPermission(
                    PermissionRequest(title: "Bash", description: "ls"),
                    requestID: requestId
                )
            )
        }

        @Test("Response is persisted to RoomStore when set")
        func responsePersistsToStore() {
            let roomStore = RoomStore()
            let relayClient = ViewerRelayClient()

            let requestId = "%1:PermissionRequest"
            openPermission(roomStore, requestId: requestId)

            let service = SessionDetailService(
                paneId: "%1",
                hostId: "test-pair",
                roomStore: roomStore,
                relayClient: relayClient
            )

            // Set a response
            service.responseState?.response = .accepted

            // Verify response is persisted in the store (keyed by request id).
            #expect(roomStore.response(forRequestID: requestId) == .accepted)
        }

        @Test("Response is restored when service is recreated")
        func responseRestoredOnServiceRecreation() {
            let roomStore = RoomStore()
            let relayClient = ViewerRelayClient()

            let requestId = "%1:PermissionRequest"
            openPermission(roomStore, requestId: requestId)

            // First service - set a response
            let service1 = SessionDetailService(
                paneId: "%1",
                hostId: "test-pair",
                roomStore: roomStore,
                relayClient: relayClient
            )
            service1.responseState?.response = .accepted

            // Create a new service (simulating navigation away and back)
            let service2 = SessionDetailService(
                paneId: "%1",
                hostId: "test-pair",
                roomStore: roomStore,
                relayClient: relayClient
            )

            // Response should be restored from the store
            #expect(service2.responseState?.response == .accepted)
        }

        @Test("Reply composer discards legacy optimistic feedback")
        func replyComposerDiscardsLegacyFeedback() {
            let roomStore = RoomStore()
            let relayClient = ViewerRelayClient()
            let requestId = "test-pair:%1:reply-after-stop"

            roomStore.setResponse(.promptSubmitted, forRequestID: requestId)
            pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .idle)

            let service = SessionDetailService(
                paneId: "%1",
                hostId: "test-pair",
                roomStore: roomStore,
                relayClient: relayClient
            )

            #expect(service.responseState?.requestID == requestId)
            #expect(service.responseState?.response == nil)
            #expect(roomStore.response(forRequestID: requestId) == nil)
        }

        @Test("Different response types are persisted correctly")
        func differentResponseTypesPersist() {
            let roomStore = RoomStore()
            let relayClient = ViewerRelayClient()

            let requestId = "%1:PermissionRequest"
            openPermission(roomStore, requestId: requestId)

            let service = SessionDetailService(
                paneId: "%1",
                hostId: "test-pair",
                roomStore: roomStore,
                relayClient: relayClient
            )

            // Test different response types
            service.responseState?.response = .rejected
            #expect(roomStore.response(forRequestID: requestId) == .rejected)

            service.responseState?.response = .allQuestionsAnswered
            #expect(roomStore.response(forRequestID: requestId) == .allQuestionsAnswered)

            service.responseState?.response = .customInstructions("test input")
            if case let .customInstructions(text) = roomStore.response(forRequestID: requestId) {
                #expect(text == "test input")
            } else {
                Issue.record("Expected customInstructions response")
            }
        }
    #endif
}
