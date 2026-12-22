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

    @Test("Locally handled completion status pair preserves replyAfterStop summary on 3.1.50-compatible payloads and clears on messageless stop")
    func locallyHandledCompletionPairPreservesReplySummaryAndClearsOnMessagelessStop() throws {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // Host marks completion handled while Mac is foreground-visible, sending
        // `.doneWorking(summary)` followed by `.idle` using standard 3.1.50 fields.
        pushState(roomStore, pairId: "test-pair", sessionId: "%1", state: .working)
        for wireState in [AgentState.doneWorking(summary: "All done."), .idle] {
            let encoded = try encoder.encode(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: wireState,
                timestamp: Date()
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
                timestamp: Date()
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

        // Initial discovery (`claudeSessionID: nil → session-A`) keeps the summary and
        // confirms ownership even on legacy Hosts omitting `conversationID`.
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
            timestamp: Date()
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

        // Legacy 3.1.50 status JSON omitting `conversationID` decodes cleanly as nil.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let legacyJSON = Data(#"{"pairId":"test-pair","sessionId":"%1","pluginId":"codex","state":{"idle":{}},"timestamp":"2026-12-22T00:00:00Z"}"#.utf8)
        let decoded = try decoder.decode(AgentSessionStatusMessage.self, from: legacyJSON)
        #expect(decoded.conversationID == nil)
    }

    @Test("Legacy Host without conversationID preserves new conversation reply across first idle snapshot while clearing confirmed old summaries on silent switch")
    func legacyHostConversationSwitchKeepsNewSummaryAndClearsStaleUnchangedSummary() async {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())

        // Seed pane at conversation B (idle, no recap) and open a live service.
        let paneBIdle = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
            claudeSessionID: "session-B",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneBIdle]))
        let liveService = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )

        // Path 1: Legacy 3.1.50 Host omits `conversationID`. Conversation C completes
        // directly ("C only") and Mac marks it read, then C's first `.idle` snapshot arrives.
        for wireState in [AgentState.doneWorking(summary: "C only"), .idle] {
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: wireState,
                timestamp: Date()
            ))
        }
        let paneCIdle = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
            claudeSessionID: "session-C",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneCIdle]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "C only")
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == "C only"
        })
        let reopenedC = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        if case let .replyAfterStop(replyC)? = reopenedC.responseState?.request {
            #expect(replyC.summary == "C only")
        } else {
            Issue.record("expected replyAfterStop after reopening C")
        }

        // Path 2: Legacy Host emits `.working` before finishing conversation D ("D only")
        // + `.idle`, followed by D's first `.idle` snapshot.
        for wireState in [AgentState.working, .doneWorking(summary: "D only"), .idle] {
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: wireState,
                timestamp: Date()
            ))
        }
        let paneDIdle = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
            claudeSessionID: "session-D",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneDIdle]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "D only")
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == "D only"
        })

        // Control 1: Once D's idle snapshot confirmed ownership (new conversation ID
        // `session-C -> session-D`), switching silently to idle E with no new reply
        // clears "D only" on both live and reopened services.
        let paneEIdle = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
            claudeSessionID: "session-E",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneEIdle]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == nil
        })
        let reopenedE = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        if case let .replyAfterStop(replyE)? = reopenedE.responseState?.request {
            #expect(replyE.summary == nil)
        } else {
            Issue.record("expected empty replyAfterStop after silent switch to E")
        }

        // Control 2: Legacy completion on E (no `conversationID`) confirmed by E's
        // post-completion idle snapshot advancing `lastAgentActivityAt` from `nil`
        // to `completionTime` clears "E only" when switching silently to idle F.
        let completionTime = Date(timeIntervalSince1970: 1_797_920_000)
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "E only"),
            timestamp: completionTime
        ))
        let paneEAfterTurn = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
            lastAgentActivityAt: completionTime,
            claudeSessionID: "session-E",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneEAfterTurn]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "E only")

        let paneFIdle = PaneState(
            paneId: "%1",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
            lastAgentActivityAt: completionTime,
            claudeSessionID: "session-F",
            workspaceIdentity: workspace
        )
        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": paneFIdle]))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == nil
        })
    }

    @Test("Legacy Host in-flight snapshots do not misattribute new conversation replies or clobber same-conversation state across or within the same second", arguments: [false, true])
    func legacyHostInFlightSnapshotsPreserveReplySummaryAndOtherPanes(sameSecond: Bool) async {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()
        let ws1 = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let ws2 = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())

        func makePane(
            id: String = "%1",
            conversation: String,
            state: AgentState,
            activity: TimeInterval,
            title: String = "Agent",
            recap: SessionRecap? = nil
        ) -> PaneState {
            PaneState(
                paneId: id,
                terminalTitle: title,
                agentSession: AgentSession(paneId: id, pluginID: "codex", state: state, processRuntimeID: "runtime-1"),
                lastAgentActivityAt: Date(timeIntervalSince1970: activity),
                claudeSessionID: conversation,
                recap: recap,
                workspaceIdentity: id == "%1" ? ws1 : ws2
            )
        }

        let baseTime: TimeInterval = 1_797_918_589
        let step: TimeInterval = sameSecond ? 0 : 2

        // Control 1 (baseline-pair.log lines 10-15): A finishes -> A idle snapshot confirms
        // ownership -> standalone status(.idle) at a later second -> B idle snapshot whose
        // activity timestamp stays at baseTime must NOT be blocked and MUST clear "A response".
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .working,
            timestamp: Date(timeIntervalSince1970: baseTime)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: [
                "%1": makePane(conversation: "A", state: .working, activity: baseTime),
                "%2": makePane(id: "%2", conversation: "other", state: .idle, activity: baseTime, title: "Other 0"),
            ]
        ))
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "A response"),
            timestamp: Date(timeIntervalSince1970: baseTime)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: [
                "%1": makePane(conversation: "A", state: .idle, activity: baseTime),
                "%2": makePane(id: "%2", conversation: "other", state: .idle, activity: baseTime, title: "Other 0"),
            ]
        ))
        let liveService = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "A response")

        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .idle,
            timestamp: Date(timeIntervalSince1970: sameSecond ? baseTime : baseTime + 1)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: [
                "%1": makePane(conversation: "B", state: .idle, activity: baseTime),
                "%2": makePane(id: "%2", conversation: "other", state: .idle, activity: baseTime, title: "Other 0"),
            ]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == nil
        })

        // P2-07: Pane is on B. Legacy Host switches to C, sends doneWorking("C only")
        // without conversationID, then a stale in-flight B idle snapshot arrives ahead
        // of C's idle snapshot (both cross-second and same-second). Other pane `%2`
        // must still update on that snapshot.
        let tC = baseTime + step
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "C only"),
            timestamp: Date(timeIntervalSince1970: tC)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: [
                "%1": makePane(conversation: "B", state: .idle, activity: baseTime),
                "%2": makePane(id: "%2", conversation: "other", state: .idle, activity: baseTime, title: "Other 1"),
            ]
        ))
        #expect(roomStore.paneState(for: "%2", hostId: "test-pair")?.terminalTitle == "Other 1")
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "C only")

        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: [
                "%1": makePane(conversation: "C", state: .idle, activity: tC),
                "%2": makePane(id: "%2", conversation: "other", state: .idle, activity: baseTime, title: "Other 1"),
            ]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "C only")
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == "C only"
        })
        let reopenedC = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        if case let .replyAfterStop(replyC)? = reopenedC.responseState?.request {
            #expect(replyC.summary == "C only")
        } else {
            Issue.record("expected C only after reopening")
        }

        // Control 2 (1ms second-boundary rollover): applyState ran at T.999s (activity = T)
        // while status.timestamp rolled to T+1.000s. The real new-conversation idle snapshot
        // at activity = T must still be accepted and bind ownership to D.
        let tRollover = tC + 2
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "D rollover"),
            timestamp: Date(timeIntervalSince1970: tRollover + 1)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: [
                "%1": makePane(conversation: "D", state: .idle, activity: tRollover),
                "%2": makePane(id: "%2", conversation: "other", state: .idle, activity: baseTime, title: "Other 1"),
            ]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "D rollover")
        #expect(roomStore.paneState(for: "%1", hostId: "test-pair")?.claudeSessionID == "D")

        // P2-09 Case 1: Same conversation D is `.working`. Legacy Host sends doneWorking("D next"),
        // then an earlier `.working` snapshot arrives before D's final `.idle` snapshot.
        let tDWork = tRollover + 2
        let tDNext = tDWork + step
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .working,
            timestamp: Date(timeIntervalSince1970: tDWork)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: [
                "%1": makePane(conversation: "D", state: .working, activity: tDWork),
                "%2": makePane(id: "%2", conversation: "other", state: .idle, activity: baseTime, title: "Other 1"),
            ]
        ))
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "D next"),
            timestamp: Date(timeIntervalSince1970: tDNext)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: [
                "%1": makePane(conversation: "D", state: .working, activity: tDWork),
                "%2": makePane(id: "%2", conversation: "other", state: .idle, activity: baseTime, title: "Other 2"),
            ]
        ))
        #expect(roomStore.paneState(for: "%2", hostId: "test-pair")?.terminalTitle == "Other 2")
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "D next")

        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: [
                "%1": makePane(conversation: "D", state: .idle, activity: tDNext),
                "%2": makePane(id: "%2", conversation: "other", state: .idle, activity: baseTime, title: "Other 2"),
            ]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "D next")
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == "D next"
        })
        let reopenedDNext = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        if case let .replyAfterStop(replyDNext)? = reopenedDNext.responseState?.request {
            #expect(replyDNext.summary == "D next")
        } else {
            Issue.record("expected D next after reopening")
        }

        // P2-09 Case 2: Same conversation D has unread doneWorking("previous answer") + recap.
        // A consecutive messageless Stop clears the cache; a stale doneWorking("previous answer")
        // snapshot arrives before the final `.idle` snapshot and must not restore the old text.
        let tPrev = tDNext + 2
        let tEmpty = tPrev + step
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "previous answer"),
            timestamp: Date(timeIntervalSince1970: tPrev)
        ))
        let prevRecap = SessionRecap(tokensUsed: 1_000, summary: "previous answer")
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: [
                "%1": makePane(conversation: "D", state: .doneWorking(summary: "previous answer"), activity: tPrev, recap: prevRecap),
                "%2": makePane(id: "%2", conversation: "other", state: .idle, activity: baseTime, title: "Other 2"),
            ]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "previous answer")

        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: nil),
            timestamp: Date(timeIntervalSince1970: tEmpty)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: [
                "%1": makePane(conversation: "D", state: .doneWorking(summary: "previous answer"), activity: tPrev, recap: prevRecap),
                "%2": makePane(id: "%2", conversation: "other", state: .idle, activity: baseTime, title: "Other 3"),
            ]
        ))
        #expect(roomStore.paneState(for: "%2", hostId: "test-pair")?.terminalTitle == "Other 3")
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)

        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: [
                "%1": makePane(conversation: "D", state: .idle, activity: tEmpty),
                "%2": makePane(id: "%2", conversation: "other", state: .idle, activity: baseTime, title: "Other 3"),
            ]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == nil
        })
        let reopenedCleared = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        if case let .replyAfterStop(replyCleared)? = reopenedCleared.responseState?.request {
            #expect(replyCleared.summary == nil)
        } else {
            Issue.record("expected cleared replyAfterStop after reopening")
        }
    }

    @Test("Legacy Host switch survives stale idle (nil/0s/1s/2s) and identical-text (0s/1s/2s) old snapshots")
    func legacyHostSameTextSwitchWithInFlightOldCompletionKeepsNewReply() async {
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

        let t0: TimeInterval = 1_797_920_120

        // Case `fresh`: old conversation idle with nil activity -> new conversation completes ->
        // stale old idle (nil activity) arrives before new idle snapshot.
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "old-fresh", state: .idle, activity: nil)]
        ))
        let liveService = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "answer-fresh"),
            timestamp: Date(timeIntervalSince1970: t0)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "old-fresh", state: .idle, activity: nil)]
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "new-fresh", state: .idle, activity: t0)]
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "new-fresh", state: .idle, activity: t0)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "answer-fresh")
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == "answer-fresh"
        })
        let reopenedFresh = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
        if case let .replyAfterStop(replyFresh)? = reopenedFresh.responseState?.request {
            #expect(replyFresh.summary == "answer-fresh")
        } else {
            Issue.record("expected answer-fresh after reopening")
        }

        // Case `adjacent`: 1-second gap between old idle and new completion.
        let tAdjOld: TimeInterval = t0 + 1
        let tAdjNew: TimeInterval = tAdjOld + 1
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "old-adjacent", state: .idle, activity: tAdjOld)]
        ))
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "answer-adjacent"),
            timestamp: Date(timeIntervalSince1970: tAdjNew)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "old-adjacent", state: .idle, activity: tAdjOld)]
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "new-adjacent", state: .idle, activity: tAdjNew)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "answer-adjacent")
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == "answer-adjacent"
        })
        let reopenedAdjacent = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
        if case let .replyAfterStop(replyAdj)? = reopenedAdjacent.responseState?.request {
            #expect(replyAdj.summary == "answer-adjacent")
        } else {
            Issue.record("expected answer-adjacent after reopening")
        }

        // Case `repeat0`: same-second identical reply text ("Done" -> "Done").
        let tRepeat0: TimeInterval = tAdjNew + 1
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "Done"),
            timestamp: Date(timeIntervalSince1970: tRepeat0)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "old-repeat0", state: .doneWorking(summary: "Done"), activity: tRepeat0)]
        ))
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "Done"),
            timestamp: Date(timeIntervalSince1970: tRepeat0)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "old-repeat0", state: .doneWorking(summary: "Done"), activity: tRepeat0)]
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "new-repeat0", state: .idle, activity: tRepeat0)]
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "new-repeat0", state: .idle, activity: tRepeat0)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Done")
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == "Done"
        })
        let reopenedRepeat0 = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
        if case let .replyAfterStop(replyRepeat0)? = reopenedRepeat0.responseState?.request {
            #expect(replyRepeat0.summary == "Done")
        } else {
            Issue.record("expected Done after reopening repeat0")
        }

        let tA: TimeInterval = tRepeat0 + 1
        let tB: TimeInterval = tA + 2

        // Conversation A finishes unread with "Done" (2-second gap `repeat2`).
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "Done"),
            timestamp: Date(timeIntervalSince1970: tA)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "A", state: .doneWorking(summary: "Done"), activity: tA)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Done")
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 1)

        // Conversation B also finishes with identical text "Done" (no conversationID).
        // Stale A `.doneWorking("Done")` snapshot from tA arrives ahead of B's `.idle` snapshot.
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "Done"),
            timestamp: Date(timeIntervalSince1970: tB)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "A", state: .doneWorking(summary: "Done"), activity: tA)]
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "B", state: .idle, activity: tB)]
        ))
        // Subsequent refresh keeps B's "Done" and pendingSessionCount == 0.
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "B", state: .idle, activity: tB)]
        ))

        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Done")
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == "Done"
        })
        let reopenedB = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        if case let .replyAfterStop(replyB)? = reopenedB.responseState?.request {
            #expect(replyB.summary == "Done")
        } else {
            Issue.record("expected B's Done summary after reopening")
        }

        // Control 1: 1-second gap with identical text ("Done" -> "Done") also rejects stale baseline.
        let tC: TimeInterval = tB + 1
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "B", state: .doneWorking(summary: "Done"), activity: tB)]
        ))
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "Done"),
            timestamp: Date(timeIntervalSince1970: tC)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "B", state: .doneWorking(summary: "Done"), activity: tB)]
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "C", state: .idle, activity: tC)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Done")
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)

        // Control 2: Different text ("Done" -> "New") keeps "New" and confirms D on
        // `D .idle`, so a subsequent silent switch to E clears it.
        let tD: TimeInterval = tC + 2
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "C", state: .doneWorking(summary: "Done"), activity: tC)]
        ))
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "New"),
            timestamp: Date(timeIntervalSince1970: tD)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "C", state: .doneWorking(summary: "Done"), activity: tC)]
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "D", state: .idle, activity: tD)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "New")

        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "E", state: .idle, activity: tD)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == nil
        })
    }

    @Test("Same-second consecutive completions converge to read via snapshot and do not leak across silent switches", arguments: [false, true])
    func sameSecondConsecutiveCompletionsConvergeToReadAndClearOnSwitch(withConversationID: Bool) async {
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
        let convA: String? = withConversationID ? "A" : nil
        let convB: String? = withConversationID ? "B" : nil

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
        // "b-second" clears on both legacy and modern Hosts.
        let tNoRefresh = t0 + 1
        let convC: String? = withConversationID ? "C" : nil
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

    @Test("Legacy Host overlapping late read snapshots of earlier unread conversation preserve new reply and missing conversation IDs settle cleanly")
    func legacyHostLateReadSnapshotOfOldConversationPreservesNewReply() async {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())

        func makePane(conversation: String?, state: AgentState, activity: TimeInterval) -> PaneState {
            PaneState(
                paneId: "%1",
                agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: state, processRuntimeID: "runtime-1"),
                lastAgentActivityAt: Date(timeIntervalSince1970: activity),
                claudeSessionID: conversation,
                workspaceIdentity: workspace
            )
        }

        // Gap 0 (`same`) and Gap 1 (`adjacent`): earlier unread completion on `old` ->
        // Mac read broadcast overlaps with iOS refresh sharing the same 3.1.50 snapshot
        // build -> pane switches to `new` and sends legacy completion without
        // `conversationID` -> TWO identical late `old` idle snapshots arrive before
        // `new` idle snapshot.
        let t0: TimeInterval = 1_797_923_245
        let liveService = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        for (index, gap) in [0.0, 1.0].enumerated() {
            let tOld = t0 + 2 + TimeInterval(index * 4)
            let tNew = tOld + gap
            let oldConv = "old-\(index)"
            let newConv = "new-\(index)"
            let answer = "answer-\(index)"

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "earlier-\(index)"),
                timestamp: Date(timeIntervalSince1970: tOld)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: oldConv, state: .doneWorking(summary: "earlier-\(index)"), activity: tOld)]
            ))

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: answer),
                timestamp: Date(timeIntervalSince1970: tNew)
            ))
            // Two overlapping late `old` `.idle` snapshots must NOT claim ownership for
            // `old` or clear `answer` when `new` arrives next.
            for _ in 0..<2 {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: oldConv, state: .idle, activity: tOld)]
                ))
                #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
                #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == answer)
            }

            // Real `new` idle snapshot + subsequent refresh keep `answer`.
            for _ in 0..<2 {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: newConv, state: .idle, activity: tNew)]
                ))
            }
            #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == answer)
            #expect(await waitUntil {
                guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                return reply.summary == answer
            })
            let reopened = SessionDetailService(
                paneId: "%1",
                hostId: "test-pair",
                roomStore: roomStore,
                relayClient: relayClient
            )
            if case let .replyAfterStop(reply)? = reopened.responseState?.request {
                #expect(reply.summary == answer)
            } else {
                Issue.record("expected \(answer) after reopening")
            }
        }

        // Control: Panes whose `claudeSessionID` is nil or empty still update live
        // summaries cleanly across same-second completions and repeated idle snapshots.
        let tMissing = t0 + 20
        for (offset, missingID) in ([nil, ""] as [String?]).enumerated() {
            let replyText = "missing-id-\(offset)"
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: missingID, state: .idle, activity: tMissing)]
            ))
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: replyText),
                timestamp: Date(timeIntervalSince1970: tMissing)
            ))
            for _ in 0..<2 {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: missingID, state: .idle, activity: tMissing)]
                ))
            }
            #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == replyText)
            #expect(await waitUntil {
                guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                return reply.summary == replyText
            })
        }
    }

    @Test("Legacy Host direct-read single turn clears cached summary across SessionStart and snapshot-only switches")
    func legacyHostDirectReadSingleTurnClearsSummaryOnSwitch() async {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())

        func makePane(conversation: String, state: AgentState, activity: TimeInterval) -> PaneState {
            PaneState(
                paneId: "%1",
                agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: state, processRuntimeID: "runtime-1"),
                lastAgentActivityAt: Date(timeIntervalSince1970: activity),
                claudeSessionID: conversation,
                workspaceIdentity: workspace
            )
        }

        let t0: TimeInterval = 1_797_926_918

        // Case 1 (baseline-simple.log A -> B via SessionStart): A works, completes while
        // visible on Mac (direct read, no unread `.doneWorking` snapshot), refreshes, then
        // switches to B via SessionStart(`.idle`) + B snapshot.
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .working,
            timestamp: Date(timeIntervalSince1970: t0)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "A", state: .working, activity: t0)]
        ))
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "A only"),
            timestamp: Date(timeIntervalSince1970: t0 + 1)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "A", state: .idle, activity: t0 + 1)]
        ))
        let liveService = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "A", state: .idle, activity: t0 + 1)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "A only")

        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .idle,
            timestamp: Date(timeIntervalSince1970: t0 + 3)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "B", state: .idle, activity: t0 + 1)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == nil
        })
        let reopenedB = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
        if case let .replyAfterStop(replyB)? = reopenedB.responseState?.request {
            #expect(replyB.summary == nil)
        } else {
            Issue.record("expected empty replyAfterStop on B")
        }

        // Case 2 (baseline-simple.log B -> C via snapshot-only refreshVerifiedConversation):
        // B works, completes directly read, then switches to C via snapshot ONLY (no `.idle` status).
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .working,
            timestamp: Date(timeIntervalSince1970: t0 + 3)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "B", state: .working, activity: t0 + 3)]
        ))
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "B only"),
            timestamp: Date(timeIntervalSince1970: t0 + 4)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "B", state: .idle, activity: t0 + 4)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "B only")

        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "C", state: .idle, activity: t0 + 4)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == nil
        })
        let reopenedC = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
        if case let .replyAfterStop(replyC)? = reopenedC.responseState?.request {
            #expect(replyC.summary == nil)
        } else {
            Issue.record("expected empty replyAfterStop on C")
        }
    }

    @Test("Same-second consecutive working updates do not mask pending or resolved Codex question snapshots", arguments: [false, true])
    func sameSecondWorkingUpdatesPreservePendingAndResolvedQuestions(withConversationID: Bool) {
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

        let convID: String? = withConversationID ? "A" : nil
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

        // Control: stale `.working` snapshot after a same-second `.doneWorking` must
        // STILL be rejected so the new reply summary is not wiped.
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "Finished"),
            timestamp: Date(timeIntervalSince1970: t1),
            conversationID: convID
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(state: .working, activity: t1, questions: nil)]
        ))
        #expect(roomStore.session(for: "%1", hostId: "test-pair")?.state == .doneWorking(summary: "Finished"))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Finished")
    }

    @Test("Late working snapshot with resolved questions does not wipe a same-second completion summary")
    func lateResolvedQuestionWorkingSnapshotPreservesCompletionSummary() async {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())

        func makePane(state: AgentState, activity: TimeInterval, questions: [String]?) -> PaneState {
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

        let t0: TimeInterval = 1_797_928_732

        // Case 1 (P2-13 direct read): working with 1 pending question -> same-second
        // completion ("answer-same") -> late `.working` snapshot with 0 questions
        // (resolved in flight) -> final `.idle` snapshot + refresh.
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .working,
            timestamp: Date(timeIntervalSince1970: t0)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(state: .working, activity: t0, questions: ["q1"])]
        ))
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 1)
        let liveService = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )

        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "answer-same"),
            timestamp: Date(timeIntervalSince1970: t0)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(state: .working, activity: t0, questions: nil)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "answer-same")

        for _ in 0..<2 {
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(state: .idle, activity: t0, questions: nil)]
            ))
        }
        #expect(roomStore.session(for: "%1", hostId: "test-pair")?.pendingQuestionIDs == nil)
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "answer-same")
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == "answer-same"
        })
        let reopened = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
        if case let .replyAfterStop(reply)? = reopened.responseState?.request {
            #expect(reply.summary == "answer-same")
        } else {
            Issue.record("expected answer-same after reopening")
        }

        // Case 2 (hidden unread): late `.working` snapshot with 0 questions followed by
        // unread `.doneWorking("answer-hidden")` snapshot preserves reply and clears q1.
        let t1 = t0 + 5
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .working,
            timestamp: Date(timeIntervalSince1970: t1)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(state: .working, activity: t1, questions: ["q2"])]
        ))
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "answer-hidden"),
            timestamp: Date(timeIntervalSince1970: t1)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(state: .working, activity: t1, questions: nil)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "answer-hidden")

        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(state: .doneWorking(summary: "answer-hidden"), activity: t1, questions: nil)]
        ))
        #expect(roomStore.session(for: "%1", hostId: "test-pair")?.pendingQuestionIDs == nil)
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 1)
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "answer-hidden")
    }

    @Test("Legacy Host completionTurn confirms same-second consecutive reads for snapshot-only switches while isolating overlapping old snapshots")
    func legacyHostCompletionTurnDisambiguatesSameSecondSwitchAndOverlap() async {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())

        func makeTurn(_ id: String) -> PluginWorkflowTurn {
            PluginWorkflowTurn(nativeTurnID: id, transcriptPath: "/tmp/\(id).jsonl")
        }

        func makePane(
            conversation: String,
            state: AgentState,
            activity: TimeInterval,
            turn: PluginWorkflowTurn?
        ) -> PaneState {
            PaneState(
                paneId: "%1",
                agentSession: AgentSession(
                    paneId: "%1",
                    pluginID: "codex",
                    state: state,
                    processRuntimeID: "runtime-1",
                    completionTurn: turn
                ),
                lastAgentActivityAt: Date(timeIntervalSince1970: activity),
                claudeSessionID: conversation,
                workspaceIdentity: workspace
            )
        }

        let t0: TimeInterval = 1_797_928_650
        let turn1 = makeTurn("turn-1")
        let turn2 = makeTurn("turn-2")

        // Case 1 (baseline-turn.log A -> B snapshot-only): two same-second completions
        // on A (no `conversationID`, distinct `completionTurn`s) both read directly,
        // followed by snapshot-only `refreshVerifiedConversation` to B (`turn == nil`).
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .working,
            timestamp: Date(timeIntervalSince1970: t0 - 1)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "A", state: .working, activity: t0 - 1, turn: nil)]
        ))
        let liveService = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )

        for (reply, turn) in [("first", turn1), ("second", turn2)] {
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: reply),
                timestamp: Date(timeIntervalSince1970: t0),
                completionTurn: turn
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A", state: .idle, activity: t0, turn: turn)]
            ))
        }
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "second")
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)

        for _ in 0..<2 {
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "B", state: .idle, activity: t0, turn: nil)]
            ))
        }
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == nil
        })
        let reopenedB = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
        if case let .replyAfterStop(replyB)? = reopenedB.responseState?.request {
            #expect(replyB.summary == nil)
        } else {
            Issue.record("expected empty replyAfterStop on B")
        }

        // Case 2 (baseline-turn.log C -> D with extra refresh on C before switch).
        let tC = t0 + 3
        let turn5 = makeTurn("turn-5")
        let turn6 = makeTurn("turn-6")
        for (reply, turn) in [("fifth", turn5), ("sixth", turn6)] {
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: reply),
                timestamp: Date(timeIntervalSince1970: tC),
                completionTurn: turn
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "C", state: .idle, activity: tC, turn: turn)]
            ))
        }
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "C", state: .idle, activity: tC, turn: turn6)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "sixth")

        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "D", state: .idle, activity: tC, turn: nil)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == nil
        })

        // Case 3 (baseline-turn-overlap.log P2-07 control): unread `old-same` (`turnOld`)
        // -> new completion `answer-same` (`turnNew`) -> TWO delayed `old-same .idle`
        // snapshots carrying `turnOld` -> `new-same .idle` carrying `turnNew` preserves
        // `answer-same` AND confirms `new-same`, so a subsequent switch to `E` clears it.
        let tOverlap = tC + 3
        let turnOld = makeTurn("turn-old")
        let turnNew = makeTurn("turn-new")
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "earlier-same"),
            timestamp: Date(timeIntervalSince1970: tOverlap),
            completionTurn: turnOld
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "old-same", state: .doneWorking(summary: "earlier-same"), activity: tOverlap, turn: turnOld)]
        ))
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "answer-same"),
            timestamp: Date(timeIntervalSince1970: tOverlap),
            completionTurn: turnNew
        ))
        for _ in 0..<2 {
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "old-same", state: .idle, activity: tOverlap, turn: turnOld)]
            ))
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "answer-same")
        }
        for _ in 0..<2 {
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "new-same", state: .idle, activity: tOverlap, turn: turnNew)]
            ))
        }
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "answer-same")
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == "answer-same"
        })

        // Subsequent snapshot-only switch off `new-same` clears `answer-same`.
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "E", state: .idle, activity: tOverlap, turn: nil)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == nil
        })
    }

    @Test("Legacy Host overlap matrix retains B reply and clears on subsequent snapshot-only switch to C across turn/gap/stale combinations")
    func legacyHostOverlapMatrixRetainsBAndClearsOnSwitchToC() async {
        let relayClient = ViewerRelayClient()
        let base = Date(timeIntervalSince1970: 1_797_928_650)

        for useTurn in [false, true] {
            for gap in [0, 1, 2] {
                for staleCopies in [0, 1, 2] {
                    let roomStore = RoomStore()
                    let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                    let timeA = base
                    let timeB = base.addingTimeInterval(TimeInterval(gap))
                    let turnA = useTurn ? PluginWorkflowTurn(nativeTurnID: "first-\(gap)-\(staleCopies)", transcriptPath: "/tmp/a.jsonl") : nil
                    let turnB = useTurn ? PluginWorkflowTurn(nativeTurnID: "second-\(gap)-\(staleCopies)", transcriptPath: "/tmp/b.jsonl") : nil

                    func push(_ conversation: String, _ state: AgentState, _ time: Date, _ turn: PluginWorkflowTurn?) {
                        let session = AgentSession(
                            paneId: "%1",
                            pluginID: "codex",
                            state: state,
                            processRuntimeID: "runtime-1",
                            completionTurn: turn
                        )
                        let pane = PaneState(
                            paneId: "%1",
                            agentSession: session,
                            lastAgentActivityAt: time,
                            claudeSessionID: conversation,
                            workspaceIdentity: workspace
                        )
                        roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": pane]))
                    }

                    push("A", .doneWorking(summary: "old"), timeA, turnA)
                    if staleCopies == 0 {
                        push("A", .idle, timeA, turnA)
                    }
                    let liveService = SessionDetailService(
                        paneId: "%1",
                        hostId: "test-pair",
                        roomStore: roomStore,
                        relayClient: relayClient
                    )

                    roomStore.handleAgentStatus(AgentSessionStatusMessage(
                        pairId: "test-pair",
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .doneWorking(summary: "reply-B"),
                        timestamp: timeB,
                        completionTurn: turnB
                    ))
                    for _ in 0..<staleCopies {
                        push("A", .idle, timeA, turnA)
                    }
                    push("B", .idle, timeB, turnB)
                    push("B", .idle, timeB, turnB)
                    #expect(
                        roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "reply-B",
                        "expected reply-B on B for turn=\(useTurn) gap=\(gap) late=\(staleCopies)"
                    )
                    #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)

                    // Snapshot-only switch B -> C (refreshVerifiedConversation) and refresh must clear reply-B.
                    push("C", .idle, timeB, nil)
                    #expect(
                        roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil,
                        "expected nil on C for turn=\(useTurn) gap=\(gap) late=\(staleCopies)"
                    )
                    push("C", .idle, timeB, nil)
                    #expect(
                        roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil,
                        "expected nil after C refresh for turn=\(useTurn) gap=\(gap) late=\(staleCopies)"
                    )
                    #expect(await waitUntil {
                        guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                        return reply.summary == nil
                    })
                    let reopenedC = SessionDetailService(
                        paneId: "%1",
                        hostId: "test-pair",
                        roomStore: roomStore,
                        relayClient: relayClient
                    )
                    if case let .replyAfterStop(replyC)? = reopenedC.responseState?.request {
                        #expect(replyC.summary == nil)
                    } else {
                        Issue.record("expected empty replyAfterStop on C for turn=\(useTurn) gap=\(gap) late=\(staleCopies)")
                    }
                }
            }
        }
    }

    @Test("Legacy Host without turn_id confirms same-second consecutive reads via recap summary while keeping P2-07 overlap safe")
    func legacyHostRecapSummaryConfirmsSameSecondReadsWithoutBreakingOverlap() async {
        let roomStore = RoomStore()
        let relayClient = ViewerRelayClient()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())

        func makePane(
            conversation: String,
            state: AgentState,
            activity: TimeInterval,
            recapSummary: String?
        ) -> PaneState {
            PaneState(
                paneId: "%1",
                agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: state, processRuntimeID: "runtime-1"),
                lastAgentActivityAt: Date(timeIntervalSince1970: activity),
                claudeSessionID: conversation,
                recap: recapSummary.map { SessionRecap(tokensUsed: 1_000, summary: $0) },
                workspaceIdentity: workspace
            )
        }

        let t0: TimeInterval = 1_797_931_901

        // Case 1 (baseline-anon-recap.log A -> B snapshot-only, no turn_id, no conversationID):
        // A completes "first" then "second" in the same second `t0`; A's `.idle` recap updates
        // from "first" to "second", confirming A, so snapshot-only B (`recap == nil`) clears "second".
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .working,
            timestamp: Date(timeIntervalSince1970: t0 - 1)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "A", state: .working, activity: t0 - 1, recapSummary: nil)]
        ))
        let liveService = SessionDetailService(
            paneId: "%1",
            hostId: "test-pair",
            roomStore: roomStore,
            relayClient: relayClient
        )

        for reply in ["first", "second"] {
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: reply),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A", state: .idle, activity: t0, recapSummary: reply)]
            ))
        }
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "second")
        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)

        for _ in 0..<2 {
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "B", state: .idle, activity: t0, recapSummary: nil)]
            ))
        }
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == nil
        })
        let reopenedB = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
        if case let .replyAfterStop(replyB)? = reopenedB.responseState?.request {
            #expect(replyB.summary == nil)
        } else {
            Issue.record("expected empty replyAfterStop on B")
        }

        // Case 2 (baseline-anon-recap.log C -> D with extra refresh on C before switch).
        let tC = t0 + 3
        for reply in ["fifth", "sixth"] {
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: reply),
                timestamp: Date(timeIntervalSince1970: tC)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "C", state: .idle, activity: tC, recapSummary: reply)]
            ))
        }
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "C", state: .idle, activity: tC, recapSummary: "sixth")]
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "D", state: .idle, activity: tC, recapSummary: nil)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        #expect(await waitUntil {
            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
            return reply.summary == nil
        })

        // Case 3 (P2-07 control with recap — both different text and identical text "Done" -> "Done"):
        // delayed `old .idle` carrying old/unchanged recap must NOT claim ownership of the new reply.
        for (index, pair) in [("earlier", "answer"), ("Done", "Done")].enumerated() {
            let tOverlap = tC + 4 + TimeInterval(index * 4)
            let oldConv = "old-recap-\(index)"
            let newConv = "new-recap-\(index)"
            let emptyConv = "empty-recap-\(index)"

            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: oldConv, state: .idle, activity: tOverlap, recapSummary: pair.0)]
            ))
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: pair.1),
                timestamp: Date(timeIntervalSince1970: tOverlap)
            ))
            for _ in 0..<2 {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: oldConv, state: .idle, activity: tOverlap, recapSummary: pair.0)]
                ))
            }
            for _ in 0..<2 {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: newConv, state: .idle, activity: tOverlap, recapSummary: pair.1)]
                ))
            }
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == pair.1)
            #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)

            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: emptyConv, state: .idle, activity: tOverlap, recapSummary: nil)]
            ))
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        }

        // Case 4 (negative-recap protection on already-read A): if A was already read with
        // recap "earlier", and B replies "answer", a late A `.idle` snapshot carrying
        // contradicting recap "earlier" must NOT claim "answer" for A.
        let tNeg = tC + 20
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .working,
            timestamp: Date(timeIntervalSince1970: tNeg - 1)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "neg-A", state: .working, activity: tNeg - 1, recapSummary: nil)]
        ))
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "earlier"),
            timestamp: Date(timeIntervalSince1970: tNeg)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "neg-A", state: .idle, activity: tNeg, recapSummary: "earlier")]
        ))
        roomStore.handleAgentStatus(AgentSessionStatusMessage(
            pairId: "test-pair",
            sessionId: "%1",
            pluginId: "codex",
            state: .doneWorking(summary: "answer"),
            timestamp: Date(timeIntervalSince1970: tNeg)
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "neg-A", state: .idle, activity: tNeg, recapSummary: "earlier")]
        ))
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "neg-B", state: .idle, activity: tNeg, recapSummary: "answer")]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "answer")
        roomStore.handleStateUpdate(SessionStateMessage(
            pairId: "test-pair",
            paneStates: ["%1": makePane(conversation: "neg-C", state: .idle, activity: tNeg, recapSummary: nil)]
        ))
        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
    }

    @Test("Legacy Host 64-case consecutive same-second direct-read matrix retains A reply and clears on switch to B")
    func legacyHostConsecutiveSameSecondMatrixClearsSummaryOnSwitch() async {
        let relayClient = ViewerRelayClient()
        let first = Date(timeIntervalSince1970: 1_797_928_650)

        for style in ["none", "changed", "sameMoreTokens", "sameUnchanged"] {
            for useTurn in [false, true] {
                for gap in [0, 1] {
                    for sendSessionStart in [false, true] {
                        for refreshA in [false, true] {
                            let roomStore = RoomStore()
                            let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                            let second = first.addingTimeInterval(TimeInterval(gap))
                            let t1 = useTurn ? PluginWorkflowTurn(nativeTurnID: "first-\(style)", transcriptPath: "/tmp/a.jsonl") : nil
                            let t2 = useTurn ? PluginWorkflowTurn(nativeTurnID: "second-\(style)", transcriptPath: "/tmp/a.jsonl") : nil
                            let text1 = style.hasPrefix("same") ? "Done" : "first"
                            let text2 = style.hasPrefix("same") ? "Done" : "second"
                            let recap1: SessionRecap? = style == "none" ? nil : SessionRecap(tokensUsed: 100, summary: text1)
                            let recap2: SessionRecap? = style == "none" ? nil : SessionRecap(tokensUsed: style == "sameUnchanged" ? 100 : 200, summary: text2)

                            func push(
                                _ conversation: String,
                                _ state: AgentState,
                                _ time: Date,
                                _ turn: PluginWorkflowTurn?,
                                _ recap: SessionRecap? = nil
                            ) {
                                let session = AgentSession(
                                    paneId: "%1",
                                    pluginID: "codex",
                                    state: state,
                                    processRuntimeID: "runtime-1",
                                    completionTurn: turn
                                )
                                let pane = PaneState(
                                    paneId: "%1",
                                    agentSession: session,
                                    lastAgentActivityAt: time,
                                    claudeSessionID: conversation,
                                    recap: recap,
                                    workspaceIdentity: workspace
                                )
                                roomStore.handleStateUpdate(SessionStateMessage(pairId: "test-pair", paneStates: ["%1": pane]))
                            }

                            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                                pairId: "test-pair",
                                sessionId: "%1",
                                pluginId: "codex",
                                state: .working,
                                timestamp: first.addingTimeInterval(-1)
                            ))
                            push("A", .working, first.addingTimeInterval(-1), nil)
                            let liveService = SessionDetailService(
                                paneId: "%1",
                                hostId: "test-pair",
                                roomStore: roomStore,
                                relayClient: relayClient
                            )

                            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                                pairId: "test-pair",
                                sessionId: "%1",
                                pluginId: "codex",
                                state: .doneWorking(summary: text1),
                                timestamp: first,
                                completionTurn: t1
                            ))
                            push("A", .idle, first, t1, recap1)

                            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                                pairId: "test-pair",
                                sessionId: "%1",
                                pluginId: "codex",
                                state: .doneWorking(summary: text2),
                                timestamp: second,
                                completionTurn: t2
                            ))
                            push("A", .idle, second, t2, recap2)
                            if refreshA {
                                push("A", .idle, second, t2, recap2)
                            }
                            let label = "style=\(style) turn=\(useTurn) gap=\(gap) start=\(sendSessionStart) refreshA=\(refreshA)"
                            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == text2, "expected \(text2) on A for \(label)")

                            if sendSessionStart {
                                roomStore.handleAgentStatus(AgentSessionStatusMessage(
                                    pairId: "test-pair",
                                    sessionId: "%1",
                                    pluginId: "codex",
                                    state: .idle,
                                    timestamp: second.addingTimeInterval(2)
                                ))
                            }
                            push("B", .idle, second, nil)
                            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil, "expected nil on B for \(label)")
                            push("B", .idle, second, nil)
                            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil, "expected nil after B refresh for \(label)")
                            #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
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
                                #expect(replyB.summary == nil, "expected nil after reopening B for \(label)")
                            } else {
                                Issue.record("expected empty replyAfterStop on B for \(label)")
                            }
                        }
                    }
                }
            }
        }
    }

    @Test("Legacy Host read-refresh, prior-turn, and 1-second send-rollover disambiguate conversation ownership")
    func legacyHostReadRefreshPriorTurnAndSendRolloverDisambiguateOwnership() async throws {
        let relayClient = ViewerRelayClient()
        let t0: TimeInterval = 1_797_934_930

        func makePane(
            id: String = "%1",
            conversation: String,
            state: AgentState,
            activity: TimeInterval,
            turn: PluginWorkflowTurn? = nil,
            workspace: WorkspacePaneIdentity
        ) -> PaneState {
            PaneState(
                paneId: id,
                agentSession: AgentSession(
                    paneId: id,
                    pluginID: "codex",
                    state: state,
                    processRuntimeID: "runtime-1",
                    completionTurn: turn
                ),
                lastAgentActivityAt: Date(timeIntervalSince1970: activity),
                claudeSessionID: conversation,
                workspaceIdentity: workspace
            )
        }

        // 1. P2-07 `priorTurn`: even without a Viewer-side refresh annotation, a late
        // A `.idle` snapshot still carrying A's earlier native `completionTurn` proves
        // it predates B's turn-less completion and must not claim B's reply for A.
        do {
            let roomStore = RoomStore()
            let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let turnA = PluginWorkflowTurn(nativeTurnID: "initial-priorTurn", transcriptPath: "/tmp/a.jsonl")

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date(timeIntervalSince1970: t0 - 1)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "old-priorTurn", state: .working, activity: t0 - 1, workspace: workspace)]
            ))
            let liveService = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "earlier-priorTurn"),
                timestamp: Date(timeIntervalSince1970: t0),
                completionTurn: turnA
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "old-priorTurn", state: .idle, activity: t0, turn: turnA, workspace: workspace)]
            ))

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "answer-priorTurn"),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            // Delayed A `.idle` snapshot still carries `turnA` (no `mayPredateRecentStatusPaneIDs`).
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "old-priorTurn", state: .idle, activity: t0, turn: turnA, workspace: workspace)]
            ))
            // B `.idle` snapshot + refresh preserve "answer-priorTurn" and confirm B.
            for _ in 0..<2 {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "new-priorTurn", state: .idle, activity: t0, workspace: workspace)]
                ))
            }
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "answer-priorTurn")
            #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
            #expect(await waitUntil {
                guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                return reply.summary == "answer-priorTurn"
            })
            let reopenedB = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
            if case let .replyAfterStop(replyB)? = reopenedB.responseState?.request {
                #expect(replyB.summary == "answer-priorTurn")
            } else {
                Issue.record("expected replyAfterStop preserving B summary for priorTurn")
            }

            // Snapshot-only switch to empty C clears B's confirmed summary.
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "empty-priorTurn", state: .idle, activity: t0, workspace: workspace)]
            ))
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
            #expect(await waitUntil {
                guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                return reply.summary == nil
            })
        }

        // 2. P2-07 `same` (gap 0) and `later` (gap 1): when a Viewer refresh response
        // arrives after a new unattributed completion (`mayPredateRecentStatusPaneIDs`
        // contains "%1"), the late A `.idle` snapshot does not claim B's reply.
        for gap in [0, 1] {
            let roomStore = RoomStore()
            let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let tB = t0 + TimeInterval(gap)

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date(timeIntervalSince1970: t0 - 1)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "old-\(gap)", state: .working, activity: t0 - 1, workspace: workspace)]
            ))
            let liveService = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "earlier-\(gap)"),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "old-\(gap)", state: .idle, activity: t0, workspace: workspace)]
            ))

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "answer-\(gap)"),
                timestamp: Date(timeIntervalSince1970: tB)
            ))
            // Delayed refresh response for A annotated for "%1".
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "old-\(gap)", state: .idle, activity: t0, workspace: workspace)],
                mayPredateRecentStatusPaneIDs: ["%1"]
            ))
            for _ in 0..<2 {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "new-\(gap)", state: .idle, activity: tB, workspace: workspace)]
                ))
            }
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "answer-\(gap)")
            #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
            #expect(await waitUntil {
                guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                return reply.summary == "answer-\(gap)"
            })
            let reopenedB = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
            if case let .replyAfterStop(replyB)? = reopenedB.responseState?.request {
                #expect(replyB.summary == "answer-\(gap)")
            } else {
                Issue.record("expected replyAfterStop preserving B summary for gap=\(gap)")
            }

            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "empty-\(gap)", state: .idle, activity: tB, workspace: workspace)]
            ))
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
            #expect(await waitUntil {
                guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                return reply.summary == nil
            })
        }

        // 3. P2-09 `roll`: consecutive same-second direct reads on A where the second
        // status timestamp rolls over to `t0 + 1` (and no refresh was preempted for "%1",
        // even if an unrelated pane "%2" was preempted) still confirm A and clear on B.
        for (priorHadTurn, preemptedOtherPane) in [(false, false), (true, false), (false, true)] {
            let roomStore = RoomStore()
            let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let firstTurn = priorHadTurn ? PluginWorkflowTurn(nativeTurnID: "roll-first", transcriptPath: "/tmp/roll.jsonl") : nil

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date(timeIntervalSince1970: t0 - 1)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "roll-A", state: .working, activity: t0 - 1, workspace: workspace)]
            ))
            let liveService = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "first-roll"),
                timestamp: Date(timeIntervalSince1970: t0),
                completionTurn: firstTurn
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "roll-A", state: .idle, activity: t0, turn: firstTurn, workspace: workspace)]
            ))

            // Second completion recorded at `t0` on Host, sent at `t0 + 1` (rollover).
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "second-roll"),
                timestamp: Date(timeIntervalSince1970: t0 + 1)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "roll-A", state: .idle, activity: t0, workspace: workspace)],
                mayPredateRecentStatusPaneIDs: preemptedOtherPane ? ["%2"] : []
            ))
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "second-roll")
            #expect(await waitUntil {
                guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                return reply.summary == "second-roll"
            })

            // Snapshot-only switch to empty B + refresh must clear "second-roll".
            for _ in 0..<2 {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "roll-B", state: .idle, activity: t0, workspace: workspace)]
                ))
            }
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
            #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
            #expect(await waitUntil {
                guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                return reply.summary == nil
            })
            let reopenedB = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
            if case let .replyAfterStop(replyB)? = reopenedB.responseState?.request {
                #expect(replyB.summary == nil)
            } else {
                Issue.record("expected empty replyAfterStop on B after rollover switch")
            }
        }

        // 4. `mayPredateRecentStatusPaneIDs` is client-local and never encoded on the wire.
        let encoded = try JSONEncoder().encode(SessionStateMessage(
            pairId: "test-pair",
            paneStates: [:],
            mayPredateRecentStatusPaneIDs: ["%1"]
        ))
        let jsonText = String(decoding: encoded, as: UTF8.self)
        #expect(!jsonText.contains("mayPredateRecentStatus"))
        let decoded = try JSONDecoder().decode(SessionStateMessage.self, from: encoded)
        #expect(decoded.mayPredateRecentStatusPaneIDs.isEmpty)
    }

    @Test("Legacy Host unsolicited broadcast and overlapping refresh attribution matrix")
    func legacyHostUnsolicitedBroadcastAndOverlappingRefreshMatrix() async {
        let relayClient = ViewerRelayClient()
        let t0: TimeInterval = 1_797_937_360

        func makePane(
            conversation: String,
            state: AgentState,
            activity: TimeInterval,
            turn: PluginWorkflowTurn? = nil,
            recap: SessionRecap? = nil,
            telemetry: SessionTelemetry? = nil,
            cliSessionState: CLIRoomState? = nil,
            workspace: WorkspacePaneIdentity
        ) -> PaneState {
            var pane = PaneState(
                paneId: "%1",
                agentSession: AgentSession(
                    paneId: "%1",
                    pluginID: "codex",
                    state: state,
                    processRuntimeID: "runtime-1",
                    completionTurn: turn
                ),
                lastAgentActivityAt: Date(timeIntervalSince1970: activity),
                claudeSessionID: conversation,
                recap: recap,
                workspaceIdentity: workspace
            )
            pane.telemetry = telemetry
            pane.cliSessionState = cliSessionState
            return pane
        }

        // 1. Cover every distinguishable cell across direct delivery, Viewer refresh,
        // unsolicited Host broadcast, and room-menu metadata override broadcast
        // (47/48 combinations; `host + none + sourceB + delta 0` is bit-for-bit
        // identical to `direct + none + sourceA + delta 0` on 3.1.50 and intentionally
        // favors preventing A->B summary leaks).
        for mode in ["direct", "viewer", "host", "metadata"] {
            for evidence in ["none", "turn", "recap"] {
                for sourceB in [false, true] {
                    for delta in [0, 1] {
                        if mode == "host", evidence == "none", sourceB, delta == 0 {
                            continue
                        }
                        let roomStore = RoomStore()
                        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                        let label = "mode=\(mode) evidence=\(evidence) source=\(sourceB ? "B" : "A") delta=\(delta)"
                        let t1 = evidence == "turn" ? PluginWorkflowTurn(nativeTurnID: "one-\(label)", transcriptPath: "/tmp/a.jsonl") : nil
                        let sent = t0 + TimeInterval(delta)
                        let firstRecap: SessionRecap? = evidence == "recap" ? SessionRecap(tokensUsed: 100, summary: "first") : nil
                        let secondRecap: SessionRecap? = evidence == "recap" ? SessionRecap(tokensUsed: 200, summary: "second") : nil

                        roomStore.handleAgentStatus(AgentSessionStatusMessage(
                            pairId: "test-pair",
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .working,
                            timestamp: Date(timeIntervalSince1970: t0 - 1)
                        ))
                        roomStore.handleStateUpdate(SessionStateMessage(
                            pairId: "test-pair",
                            paneStates: ["%1": makePane(conversation: "A", state: .working, activity: t0 - 1, workspace: workspace)]
                        ))
                        let liveService = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)

                        roomStore.handleAgentStatus(AgentSessionStatusMessage(
                            pairId: "test-pair",
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: "first"),
                            timestamp: Date(timeIntervalSince1970: t0),
                            completionTurn: t1
                        ))
                        roomStore.handleStateUpdate(SessionStateMessage(
                            pairId: "test-pair",
                            paneStates: ["%1": makePane(conversation: "A", state: .idle, activity: t0, turn: t1, recap: firstRecap, workspace: workspace)]
                        ))

                        roomStore.handleAgentStatus(AgentSessionStatusMessage(
                            pairId: "test-pair",
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: "second"),
                            timestamp: Date(timeIntervalSince1970: sent)
                        ))
                        if mode != "direct" {
                            roomStore.handleStateUpdate(SessionStateMessage(
                                pairId: "test-pair",
                                paneStates: [
                                    "%1": makePane(
                                        conversation: "A",
                                        state: .idle,
                                        activity: t0,
                                        turn: t1,
                                        recap: firstRecap,
                                        cliSessionState: mode == "metadata" ? .waiting : nil,
                                        workspace: workspace
                                    ),
                                ],
                                mayPredateRecentStatusPaneIDs: mode == "viewer" ? ["%1"] : []
                            ))
                        }
                        if !sourceB {
                            roomStore.handleStateUpdate(SessionStateMessage(
                                pairId: "test-pair",
                                paneStates: ["%1": makePane(conversation: "A", state: .idle, activity: t0, turn: nil, recap: secondRecap, workspace: workspace)]
                            ))
                            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "second", "expected A summary for \(label)")
                        }

                        let bActivity = sourceB ? sent : t0
                        for _ in 0..<2 {
                            roomStore.handleStateUpdate(SessionStateMessage(
                                pairId: "test-pair",
                                paneStates: ["%1": makePane(conversation: "B", state: .idle, activity: bActivity, workspace: workspace)]
                            ))
                        }
                        let expectedOnB: String? = sourceB ? "second" : nil
                        #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == expectedOnB, "unexpected B cache for \(label)")
                        #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
                        #expect(await waitUntil {
                            guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                            return reply.summary == expectedOnB
                        })
                        let reopenedB = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
                        if case let .replyAfterStop(replyB)? = reopenedB.responseState?.request {
                            #expect(replyB.summary == expectedOnB, "unexpected reopened B summary for \(label)")
                        } else {
                            Issue.record("expected replyAfterStop on B for \(label)")
                        }

                        if sourceB {
                            roomStore.handleStateUpdate(SessionStateMessage(
                                pairId: "test-pair",
                                paneStates: ["%1": makePane(conversation: "C", state: .idle, activity: bActivity, workspace: workspace)]
                            ))
                            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil, "expected C cleared for \(label)")
                            #expect(await waitUntil {
                                guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                                return reply.summary == nil
                            })
                        }
                    }
                }
            }
        }

        // 2. P2-09 `viewerRecap` (untouched turn-1 recap on 3.1.50 when turn 2 has no
        // new telemetry) and `viewerLater` (A advances to `t0 + 1` after a preempted
        // Viewer refresh): A confirms its second reply and silent switch to B clears it.
        for (tag, advanceActivity, staleRecap) in [("viewerRecap", false, true), ("viewerLater", true, false)] {
            let roomStore = RoomStore()
            let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let priorRecap: SessionRecap? = staleRecap ? SessionRecap(tokensUsed: 150, summary: "earlier-\(tag)") : nil
            let tSecond = advanceActivity ? t0 + 1 : t0

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date(timeIntervalSince1970: t0 - 1)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A-\(tag)", state: .working, activity: t0 - 1, workspace: workspace)]
            ))
            let liveService = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "earlier-\(tag)"),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A-\(tag)", state: .idle, activity: t0, recap: priorRecap, workspace: workspace)]
            ))

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "answer-\(tag)"),
                timestamp: Date(timeIntervalSince1970: tSecond)
            ))
            // Preempted Viewer refresh of A carrying prior state.
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A-\(tag)", state: .idle, activity: t0, recap: priorRecap, workspace: workspace)],
                mayPredateRecentStatusPaneIDs: ["%1"]
            ))
            // Post-read A `.idle` (still carrying untouched `priorRecap` in `viewerRecap`).
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A-\(tag)", state: .idle, activity: tSecond, recap: priorRecap, workspace: workspace)]
            ))
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "answer-\(tag)")

            // Silent switch to empty B + refresh must clear "answer-\(tag)".
            for _ in 0..<2 {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "B-\(tag)", state: .idle, activity: tSecond, workspace: workspace)]
                ))
            }
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
            #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
            #expect(await waitUntil {
                guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                return reply.summary == nil
            })
        }

        // 3. P2-07 shared pre-status build across Host broadcast + Viewer refresh
        // (`jointLater`, `jointMenu`, `jointRecap`, plus 3 duplicate stale copies):
        // repeated A `.idle` (T) snapshots (first annotated, subsequent un-annotated)
        // keep tentative rollover so B `.idle` (T + 1) reclaims ownership, while
        // `jointLaterA` (A advances to T + 1) and `roll` (silent B stays at T) clear.
        for (tag, staleCopies, priorOverride, withPriorRecap) in [
            ("jointLater", 2, nil as CLIRoomState?, false),
            ("jointMenu", 2, CLIRoomState.waiting, false),
            ("jointRecap", 2, nil as CLIRoomState?, true),
            ("jointTriple", 3, nil as CLIRoomState?, false),
        ] {
            let roomStore = RoomStore()
            let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let priorRecap: SessionRecap? = withPriorRecap ? SessionRecap(tokensUsed: 150, summary: "earlier-\(tag)") : nil

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date(timeIntervalSince1970: t0 - 1)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "old-\(tag)", state: .working, activity: t0 - 1, workspace: workspace)]
            ))
            let liveService = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "earlier-\(tag)"),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "old-\(tag)", state: .idle, activity: t0, recap: priorRecap, workspace: workspace)]
            ))
            if let priorOverride {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "old-\(tag)", state: .idle, activity: t0, cliSessionState: priorOverride, workspace: workspace)]
                ))
            }

            // B completes at `t0 + 1` before the shared pre-status A `.idle` (t0) build ships.
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "answer-\(tag)"),
                timestamp: Date(timeIntervalSince1970: t0 + 1)
            ))
            for copyIndex in 0..<staleCopies {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "old-\(tag)", state: .idle, activity: t0, recap: priorRecap, workspace: workspace)],
                    mayPredateRecentStatusPaneIDs: copyIndex == 0 ? ["%1"] : []
                ))
            }

            for _ in 0..<2 {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "new-\(tag)", state: .idle, activity: t0 + 1, workspace: workspace)]
                ))
            }
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "answer-\(tag)", "expected B summary preserved for \(tag)")
            #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
            #expect(await waitUntil {
                guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                return reply.summary == "answer-\(tag)"
            })
            let reopenedB = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
            if case let .replyAfterStop(replyB)? = reopenedB.responseState?.request {
                #expect(replyB.summary == "answer-\(tag)", "expected reopened B summary preserved for \(tag)")
            } else {
                Issue.record("expected replyAfterStop on B for \(tag)")
            }

            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "empty-\(tag)", state: .idle, activity: t0 + 1, workspace: workspace)]
            ))
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil, "expected C cleared for \(tag)")
            #expect(await waitUntil {
                guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                return reply.summary == nil
            })
        }

        // Counterpart `jointLaterA`: two shared stale A `.idle` (t0) copies followed
        // by A's own real `.idle` (t0 + 1) promote A to permanent confirmation and
        // clear on silent switch to empty B (t0 + 1).
        do {
            let roomStore = RoomStore()
            let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date(timeIntervalSince1970: t0 - 1)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A-jointLaterA", state: .working, activity: t0 - 1, workspace: workspace)]
            ))
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "earlier-jointLaterA"),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A-jointLaterA", state: .idle, activity: t0, workspace: workspace)]
            ))
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "answer-jointLaterA"),
                timestamp: Date(timeIntervalSince1970: t0 + 1)
            ))
            for copyIndex in 0..<2 {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "A-jointLaterA", state: .idle, activity: t0, workspace: workspace)],
                    mayPredateRecentStatusPaneIDs: copyIndex == 0 ? ["%1"] : []
                ))
            }
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A-jointLaterA", state: .idle, activity: t0 + 1, workspace: workspace)]
            ))
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "answer-jointLaterA")
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "B-jointLaterA", state: .idle, activity: t0 + 1, workspace: workspace)]
            ))
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        }

        // 4. P2-09 post-completion manual room override (`manual`, `manualSameSec`,
        // `manualRecap`, `manualIdleNextSec`): when user sets `cliSessionState = .waiting`
        // AFTER A completes (before A's first post-read `.idle` snapshot ships),
        // positive evidence (`.working -> .idle`, advancing activity, or matching new
        // recap) still confirms A so silent switch to empty B clears A's reply.
        for (tag, fromIdle, gap, withMatchingRecap) in [
            ("manual", false, 1, false),
            ("manualSameSec", false, 0, false),
            ("manualRecap", false, 1, true),
            ("manualIdleNextSec", true, 1, false),
        ] {
            let roomStore = RoomStore()
            let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let tDone = t0 + TimeInterval(gap)
            let answer = "answer-\(tag)"
            let matchingRecap: SessionRecap? = withMatchingRecap ? SessionRecap(tokensUsed: 150, summary: answer) : nil

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A-\(tag)", state: .working, activity: t0, workspace: workspace)]
            ))
            let liveService = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)

            if fromIdle {
                roomStore.handleAgentStatus(AgentSessionStatusMessage(
                    pairId: "test-pair",
                    sessionId: "%1",
                    pluginId: "codex",
                    state: .doneWorking(summary: "earlier-\(tag)"),
                    timestamp: Date(timeIntervalSince1970: t0)
                ))
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "A-\(tag)", state: .idle, activity: t0, workspace: workspace)]
                ))
            }

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: answer),
                timestamp: Date(timeIntervalSince1970: tDone)
            ))
            if !fromIdle {
                // Delayed in-flight `.working` refresh arrives ahead of the post-read `.idle`.
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "A-\(tag)", state: .working, activity: t0, workspace: workspace)],
                    mayPredateRecentStatusPaneIDs: ["%1"]
                ))
            }
            // User manually marks room `.waiting` before Host pushes A's post-read `.idle`.
            for _ in 0..<2 {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: [
                        "%1": makePane(
                            conversation: "A-\(tag)",
                            state: .idle,
                            activity: tDone,
                            recap: matchingRecap,
                            cliSessionState: .waiting,
                            workspace: workspace
                        ),
                    ]
                ))
            }
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == answer, "expected A to retain summary for \(tag)")

            for _ in 0..<2 {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "B-\(tag)", state: .idle, activity: tDone, workspace: workspace)]
                ))
            }
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil, "expected B cleared for \(tag)")
            #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
            #expect(await waitUntil {
                guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                return reply.summary == nil
            })
            let reopenedB = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
            if case let .replyAfterStop(replyB)? = reopenedB.responseState?.request {
                #expect(replyB.summary == nil, "expected reopened B cleared for \(tag)")
            } else {
                Issue.record("expected empty replyAfterStop on B for \(tag)")
            }
        }

        // 5. P2-07 same-second duplicate stale A snapshots with positive cumulative
        // telemetry (`dualB`, `dualMenuB` vs `dualA`): when telemetry.tokensUsed > 0,
        // 3.1.50 rewrites `recap.summary` on every completion of A, so repeated A `.idle`
        // copies still carrying the earlier recap stay rejected and B keeps its summary;
        // when A completes again and rewrites its recap, A confirms and empty B clears.
        for (tag, sourceB, priorOverride) in [
            ("dualB", true, nil as CLIRoomState?),
            ("dualMenuB", true, CLIRoomState.waiting),
            ("dualA", false, nil as CLIRoomState?),
        ] {
            let roomStore = RoomStore()
            let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let telemetry = SessionTelemetry(tokensUsed: 150)
            let earlier = "earlier-\(tag)"
            let answer = "answer-\(tag)"
            let earlierRecap = SessionRecap(telemetry: telemetry, projectName: nil, summary: earlier, isFinal: false)
            let answerRecap = SessionRecap(telemetry: telemetry, projectName: nil, summary: answer, isFinal: false)

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date(timeIntervalSince1970: t0 - 1)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "old-\(tag)", state: .working, activity: t0 - 1, workspace: workspace)]
            ))
            let liveService = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: earlier),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: [
                    "%1": makePane(
                        conversation: "old-\(tag)",
                        state: .idle,
                        activity: t0,
                        recap: earlierRecap,
                        telemetry: telemetry,
                        workspace: workspace
                    ),
                ]
            ))
            if let priorOverride {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: [
                        "%1": makePane(
                            conversation: "old-\(tag)",
                            state: .idle,
                            activity: t0,
                            recap: earlierRecap,
                            telemetry: telemetry,
                            cliSessionState: priorOverride,
                            workspace: workspace
                        ),
                    ]
                ))
            }

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: answer),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            for copyIndex in 0..<2 {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: [
                        "%1": makePane(
                            conversation: "old-\(tag)",
                            state: .idle,
                            activity: t0,
                            recap: earlierRecap,
                            telemetry: telemetry,
                            workspace: workspace
                        ),
                    ],
                    mayPredateRecentStatusPaneIDs: copyIndex == 0 ? ["%1"] : []
                ))
            }

            if sourceB {
                for _ in 0..<2 {
                    roomStore.handleStateUpdate(SessionStateMessage(
                        pairId: "test-pair",
                        paneStates: ["%1": makePane(conversation: "new-\(tag)", state: .idle, activity: t0, workspace: workspace)]
                    ))
                }
                #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == answer, "expected B summary preserved for \(tag)")
                #expect(await waitUntil {
                    guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                    return reply.summary == answer
                })
                let reopenedB = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
                if case let .replyAfterStop(replyB)? = reopenedB.responseState?.request {
                    #expect(replyB.summary == answer, "expected reopened B summary for \(tag)")
                } else {
                    Issue.record("expected replyAfterStop on B for \(tag)")
                }

                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "empty-\(tag)", state: .idle, activity: t0, workspace: workspace)]
                ))
                #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil, "expected C cleared for \(tag)")
            } else {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: [
                        "%1": makePane(
                            conversation: "old-\(tag)",
                            state: .idle,
                            activity: t0,
                            recap: answerRecap,
                            telemetry: telemetry,
                            workspace: workspace
                        ),
                    ]
                ))
                #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == answer)
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "empty-\(tag)", state: .idle, activity: t0, workspace: workspace)]
                ))
                #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil, "expected empty B cleared for \(tag)")
                #expect(await waitUntil {
                    guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                    return reply.summary == nil
                })
            }
        }

        // 6. P2-09 `idleSameOldTurn` & `menuSameOldTurn`: A previously confirmed a
        // turn-tagged reply, then completes again in the same second without a turn
        // and the user marks the room `.waiting` before A's post-read snapshot ships.
        // Clearing the prior `completionTurn` positively confirms A so empty B clears.
        for (tag, annotatedDelay, extraRefresh) in [
            ("idleSameOldTurn", true, true),
            ("idleSameOldTurnNoRefresh", true, false),
            ("menuSameOldTurn", false, true),
        ] {
            let roomStore = RoomStore()
            let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let priorTurn = PluginWorkflowTurn(nativeTurnID: "prior-\(tag)", transcriptPath: "/tmp/\(tag).jsonl")
            let answer = "answer-\(tag)"

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date(timeIntervalSince1970: t0 - 1)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A-\(tag)", state: .working, activity: t0 - 1, workspace: workspace)]
            ))
            let liveService = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "first-\(tag)"),
                timestamp: Date(timeIntervalSince1970: t0),
                completionTurn: priorTurn
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A-\(tag)", state: .idle, activity: t0, turn: priorTurn, workspace: workspace)]
            ))

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: answer),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            // Delayed pre-status snapshot still carries `priorTurn`.
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A-\(tag)", state: .idle, activity: t0, turn: priorTurn, workspace: workspace)],
                mayPredateRecentStatusPaneIDs: annotatedDelay ? ["%1"] : []
            ))
            // Post-read snapshot has cleared `completionTurn` to `nil` and carries manual `.waiting`.
            let postReadCopies = extraRefresh ? 2 : 1
            for _ in 0..<postReadCopies {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "A-\(tag)", state: .idle, activity: t0, turn: nil, cliSessionState: .waiting, workspace: workspace)]
                ))
            }
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == answer, "expected A to retain summary for \(tag)")

            for _ in 0..<2 {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "B-\(tag)", state: .idle, activity: t0, workspace: workspace)]
                ))
            }
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil, "expected B cleared for \(tag)")
            #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
            #expect(await waitUntil {
                guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                return reply.summary == nil
            })
            let reopenedB = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
            if case let .replyAfterStop(replyB)? = reopenedB.responseState?.request {
                #expect(replyB.summary == nil, "expected reopened B cleared for \(tag)")
            } else {
                Issue.record("expected empty replyAfterStop on B for \(tag)")
            }
        }

        // 7. P2-07 late telemetry without recap (`afterSingleB`, `afterB`, `afterMenuB`
        // vs `afterA`, `afterSingleA`, and post-completion first-telemetry control):
        // when telemetry arrived after A's first turn (so preBaseline has positive
        // telemetry and `recap == nil`), any delayed A `.idle` snapshot still lacking
        // a matching recap cannot claim B's same-second completion; meanwhile if
        // telemetry first arrives only *after* A's second completion, A still confirms.
        for (tag, sourceB, staleCopies, priorOverride) in [
            ("afterSingleB", true, 1, nil as CLIRoomState?),
            ("afterB", true, 2, nil as CLIRoomState?),
            ("afterMenuB", true, 2, CLIRoomState.waiting),
            ("afterSingleA", false, 1, nil as CLIRoomState?),
            ("afterA", false, 2, nil as CLIRoomState?),
        ] {
            let roomStore = RoomStore()
            let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let telemetry = SessionTelemetry(tokensUsed: 150)
            let earlier = "earlier-\(tag)"
            let answer = "answer-\(tag)"
            let answerRecap = SessionRecap(telemetry: telemetry, projectName: nil, summary: answer, isFinal: false)

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date(timeIntervalSince1970: t0 - 1)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "old-\(tag)", state: .working, activity: t0 - 1, workspace: workspace)]
            ))
            let liveService = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)

            // Turn 1 finishes before telemetry arrives (`recap == nil`, `telemetry == nil`).
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: earlier),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "old-\(tag)", state: .idle, activity: t0, workspace: workspace)]
            ))
            // Independent telemetry update lands on A without writing a recap.
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: [
                    "%1": makePane(
                        conversation: "old-\(tag)",
                        state: .idle,
                        activity: t0,
                        recap: nil,
                        telemetry: telemetry,
                        workspace: workspace
                    ),
                ]
            ))
            if let priorOverride {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: [
                        "%1": makePane(
                            conversation: "old-\(tag)",
                            state: .idle,
                            activity: t0,
                            recap: nil,
                            telemetry: telemetry,
                            cliSessionState: priorOverride,
                            workspace: workspace
                        ),
                    ]
                ))
            }

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: answer),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            for copyIndex in 0..<staleCopies {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: [
                        "%1": makePane(
                            conversation: "old-\(tag)",
                            state: .idle,
                            activity: t0,
                            recap: nil,
                            telemetry: telemetry,
                            workspace: workspace
                        ),
                    ],
                    mayPredateRecentStatusPaneIDs: (staleCopies > 1 && copyIndex == 0) ? ["%1"] : []
                ))
            }

            if sourceB {
                for _ in 0..<2 {
                    roomStore.handleStateUpdate(SessionStateMessage(
                        pairId: "test-pair",
                        paneStates: ["%1": makePane(conversation: "new-\(tag)", state: .idle, activity: t0, workspace: workspace)]
                    ))
                }
                #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == answer, "expected B summary preserved for \(tag)")
                #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
                #expect(await waitUntil {
                    guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                    return reply.summary == answer
                })
                let reopenedB = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
                if case let .replyAfterStop(replyB)? = reopenedB.responseState?.request {
                    #expect(replyB.summary == answer, "expected reopened B summary preserved for \(tag)")
                } else {
                    Issue.record("expected replyAfterStop on B for \(tag)")
                }

                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "empty-\(tag)", state: .idle, activity: t0, workspace: workspace)]
                ))
                #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil, "expected C cleared for \(tag)")
            } else {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: [
                        "%1": makePane(
                            conversation: "old-\(tag)",
                            state: .idle,
                            activity: t0,
                            recap: answerRecap,
                            telemetry: telemetry,
                            workspace: workspace
                        ),
                    ]
                ))
                #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == answer, "expected A summary for \(tag)")
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "empty-\(tag)", state: .idle, activity: t0, workspace: workspace)]
                ))
                #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil, "expected empty B cleared for \(tag)")
                #expect(await waitUntil {
                    guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                    return reply.summary == nil
                })
            }
        }

        // Control: telemetry arrives for the *first* time only after A's second completion
        // (`preBaseline.hasPositiveTelemetry == false`, incoming has `tokensUsed = 150`
        // and `recap == nil`). A must still confirm and clear on silent switch to empty B.
        do {
            let roomStore = RoomStore()
            let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let telemetry = SessionTelemetry(tokensUsed: 150)

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date(timeIntervalSince1970: t0 - 1)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A-firstUsageAfter", state: .working, activity: t0 - 1, workspace: workspace)]
            ))
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "first-usageAfter"),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A-firstUsageAfter", state: .idle, activity: t0, workspace: workspace)]
            ))

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "second-usageAfter"),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: [
                    "%1": makePane(
                        conversation: "A-firstUsageAfter",
                        state: .idle,
                        activity: t0,
                        recap: nil,
                        telemetry: telemetry,
                        workspace: workspace
                    ),
                ]
            ))
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "second-usageAfter")
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "B-firstUsageAfter", state: .idle, activity: t0, workspace: workspace)]
            ))
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil)
        }

        // 8. P2-07 same-text "Done" with lagging recap telemetry (`singleB`, `sharedB`,
        // `menuB`, `toolLagB` vs `singleA`, `sharedA`, `postA`, `unchangedA`): when
        // pre-status telemetry already advanced past A's prior recap counters, a delayed
        // A `.idle` carrying that lagging recap cannot claim B's same-second "Done";
        // meanwhile `postA` (telemetry climbs only *after* completion) and `unchangedA`
        // still confirm A and clear on empty B.
        let telemetry100 = SessionTelemetry(tokensUsed: 100, costUSD: 0.01, toolInvocations: 1)
        let telemetry150 = SessionTelemetry(tokensUsed: 150, costUSD: 0.01, toolInvocations: 1)
        let telemetryMoreTools = SessionTelemetry(tokensUsed: 100, costUSD: 0.02, toolInvocations: 2)
        for (tag, sourceB, staleCopies, priorOverride, preTelemetry) in [
            ("singleB", true, 1, nil as CLIRoomState?, telemetry150),
            ("sharedB", true, 2, nil as CLIRoomState?, telemetry150),
            ("menuB", true, 2, CLIRoomState.waiting, telemetry150),
            ("toolLagB", true, 1, nil as CLIRoomState?, telemetryMoreTools),
            ("singleA", false, 1, nil as CLIRoomState?, telemetry150),
            ("sharedA", false, 2, nil as CLIRoomState?, telemetry150),
        ] {
            let roomStore = RoomStore()
            let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let recap100 = SessionRecap(telemetry: telemetry100, projectName: nil, summary: "Done", isFinal: false)
            let updatedRecap = SessionRecap(telemetry: preTelemetry, projectName: nil, summary: "Done", isFinal: false)

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date(timeIntervalSince1970: t0 - 1)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "old-\(tag)", state: .working, activity: t0 - 1, workspace: workspace)]
            ))
            let liveService = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "Done"),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: [
                    "%1": makePane(
                        conversation: "old-\(tag)",
                        state: .idle,
                        activity: t0,
                        recap: recap100,
                        telemetry: telemetry100,
                        workspace: workspace
                    ),
                ]
            ))
            // Independent telemetry update advances A's cumulative usage while recap stays at 100.
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: [
                    "%1": makePane(
                        conversation: "old-\(tag)",
                        state: .idle,
                        activity: t0,
                        recap: recap100,
                        telemetry: preTelemetry,
                        workspace: workspace
                    ),
                ]
            ))
            if let priorOverride {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: [
                        "%1": makePane(
                            conversation: "old-\(tag)",
                            state: .idle,
                            activity: t0,
                            recap: recap100,
                            telemetry: preTelemetry,
                            cliSessionState: priorOverride,
                            workspace: workspace
                        ),
                    ]
                ))
            }

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "Done"),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            for copyIndex in 0..<staleCopies {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: [
                        "%1": makePane(
                            conversation: "old-\(tag)",
                            state: .idle,
                            activity: t0,
                            recap: recap100,
                            telemetry: preTelemetry,
                            workspace: workspace
                        ),
                    ],
                    mayPredateRecentStatusPaneIDs: (staleCopies > 1 && copyIndex == 0) ? ["%1"] : []
                ))
            }

            if sourceB {
                for _ in 0..<2 {
                    roomStore.handleStateUpdate(SessionStateMessage(
                        pairId: "test-pair",
                        paneStates: ["%1": makePane(conversation: "new-\(tag)", state: .idle, activity: t0, workspace: workspace)]
                    ))
                }
                #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Done", "expected B summary preserved for \(tag)")
                #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
                #expect(await waitUntil {
                    guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                    return reply.summary == "Done"
                })
                let reopenedB = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
                if case let .replyAfterStop(replyB)? = reopenedB.responseState?.request {
                    #expect(replyB.summary == "Done", "expected reopened B summary preserved for \(tag)")
                } else {
                    Issue.record("expected replyAfterStop on B for \(tag)")
                }

                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "empty-\(tag)", state: .idle, activity: t0, workspace: workspace)]
                ))
                #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil, "expected C cleared for \(tag)")
            } else {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: [
                        "%1": makePane(
                            conversation: "old-\(tag)",
                            state: .idle,
                            activity: t0,
                            recap: updatedRecap,
                            telemetry: preTelemetry,
                            workspace: workspace
                        ),
                    ]
                ))
                #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Done", "expected A summary for \(tag)")
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "empty-\(tag)", state: .idle, activity: t0, workspace: workspace)]
                ))
                #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil, "expected empty B cleared for \(tag)")
                #expect(await waitUntil {
                    guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                    return reply.summary == nil
                })
            }
        }

        // Controls `postA` (telemetry climbs from 100 -> 150 only *after* A's second
        // completion, so recap legitimately stays at 100) and `unchangedA` (both stay 100).
        for (tag, postTelemetry) in [("postA", telemetry150), ("unchangedA", telemetry100)] {
            let roomStore = RoomStore()
            let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let recap100 = SessionRecap(telemetry: telemetry100, projectName: nil, summary: "Done", isFinal: false)

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date(timeIntervalSince1970: t0 - 1)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A-\(tag)", state: .working, activity: t0 - 1, workspace: workspace)]
            ))
            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "Done"),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: [
                    "%1": makePane(
                        conversation: "A-\(tag)",
                        state: .idle,
                        activity: t0,
                        recap: recap100,
                        telemetry: telemetry100,
                        workspace: workspace
                    ),
                ]
            ))

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: "Done"),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: [
                    "%1": makePane(
                        conversation: "A-\(tag)",
                        state: .idle,
                        activity: t0,
                        recap: recap100,
                        telemetry: postTelemetry,
                        workspace: workspace
                    ),
                ]
            ))
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == "Done", "expected A summary for \(tag)")
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "B-\(tag)", state: .idle, activity: t0, workspace: workspace)]
            ))
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil, "expected empty B cleared for \(tag)")
        }

        // 9. P2-09 telemetry accumulator eviction/reset (`evictedFromWorking`,
        // `evictedPost120`/`149`/`150`/`151`/`160`, `evictedReadFirst160`,
        // `evictedFromIdle*`, and non-eviction control `retained255`): when
        // `OTLPTelemetryAccumulator` evicts A after 256 other sessions and
        // re-accumulates from zero (even climbing back to >= 150 before the first
        // read snapshot), A's newly stamped matching recap (or advanced activity)
        // must confirm A so silent switch to empty B clears cache, live, and
        // reopened detail views.
        let telemetry120 = SessionTelemetry(tokensUsed: 120, costUSD: 0.01, toolInvocations: 1)
        let telemetry149 = SessionTelemetry(tokensUsed: 149, costUSD: 0.01, toolInvocations: 1)
        let telemetry151 = SessionTelemetry(tokensUsed: 151, costUSD: 0.01, toolInvocations: 1)
        let telemetry160 = SessionTelemetry(tokensUsed: 160, costUSD: 0.01, toolInvocations: 1)
        for (tag, fromIdle, gap, priorRecapTelemetry, recapTelemetry, firstReadTelemetry, refreshTelemetry, summaryText) in [
            ("evictedFromWorking", false, 1, telemetry150, telemetry100, telemetry100, telemetry100, "answer-evicted"),
            ("evictedPost120", false, 1, telemetry150, telemetry100, telemetry120, telemetry120, "answer-post120"),
            ("evictedPost149", false, 1, telemetry150, telemetry100, telemetry149, telemetry149, "answer-post149"),
            ("evictedPost150", false, 1, telemetry150, telemetry100, telemetry150, telemetry150, "answer-post150"),
            ("evictedPost151", false, 1, telemetry150, telemetry100, telemetry151, telemetry151, "answer-post151"),
            ("evictedPost160", false, 1, telemetry150, telemetry100, telemetry160, telemetry160, "answer-post160"),
            ("evictedReadFirst160", false, 1, telemetry150, telemetry100, telemetry100, telemetry160, "answer-readFirst"),
            ("evictedFromIdleSameSec", true, 0, telemetry150, telemetry100, telemetry100, telemetry100, "Done"),
            ("evictedFromIdlePost160", true, 0, telemetry150, telemetry100, telemetry160, telemetry160, "Done"),
            ("evictedFromIdleIdenticalRecapNextSecPost160", true, 1, telemetry100, telemetry100, telemetry160, telemetry160, "Done"),
            ("retained255", false, 1, telemetry150, telemetry160, telemetry160, telemetry160, "answer-retained"),
        ] {
            let roomStore = RoomStore()
            let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let tDone = t0 + TimeInterval(gap)
            let priorRecap = SessionRecap(
                telemetry: priorRecapTelemetry,
                projectName: nil,
                summary: fromIdle ? "Done" : "first-\(tag)",
                isFinal: false
            )
            let newRecap = SessionRecap(telemetry: recapTelemetry, projectName: nil, summary: summaryText, isFinal: false)

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date(timeIntervalSince1970: t0 - 1)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: ["%1": makePane(conversation: "A-\(tag)", state: .working, activity: t0 - 1, workspace: workspace)]
            ))
            let liveService = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: fromIdle ? "Done" : "first-\(tag)"),
                timestamp: Date(timeIntervalSince1970: t0)
            ))
            roomStore.handleStateUpdate(SessionStateMessage(
                pairId: "test-pair",
                paneStates: [
                    "%1": makePane(
                        conversation: "A-\(tag)",
                        state: .idle,
                        activity: t0,
                        recap: priorRecap,
                        telemetry: telemetry150,
                        workspace: workspace
                    ),
                ]
            ))

            if !fromIdle {
                roomStore.handleAgentStatus(AgentSessionStatusMessage(
                    pairId: "test-pair",
                    sessionId: "%1",
                    pluginId: "codex",
                    state: .working,
                    timestamp: Date(timeIntervalSince1970: t0)
                ))
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: [
                        "%1": makePane(
                            conversation: "A-\(tag)",
                            state: .working,
                            activity: t0,
                            recap: nil,
                            telemetry: telemetry150,
                            workspace: workspace
                        ),
                    ]
                ))
            }

            roomStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "test-pair",
                sessionId: "%1",
                pluginId: "codex",
                state: .doneWorking(summary: summaryText),
                timestamp: Date(timeIntervalSince1970: tDone)
            ))
            for snapshotTelemetry in [firstReadTelemetry, refreshTelemetry] {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: [
                        "%1": makePane(
                            conversation: "A-\(tag)",
                            state: .idle,
                            activity: tDone,
                            recap: newRecap,
                            telemetry: snapshotTelemetry,
                            workspace: workspace
                        ),
                    ]
                ))
            }
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == summaryText, "expected A summary for \(tag)")

            for _ in 0..<2 {
                roomStore.handleStateUpdate(SessionStateMessage(
                    pairId: "test-pair",
                    paneStates: ["%1": makePane(conversation: "B-\(tag)", state: .idle, activity: tDone, workspace: workspace)]
                ))
            }
            #expect(roomStore.lastTurnSummary(for: "%1", hostId: "test-pair") == nil, "expected empty B cleared for \(tag)")
            #expect(Array(roomStore.paneStates.values).pendingSessionCount == 0)
            #expect(await waitUntil {
                guard case let .replyAfterStop(reply)? = liveService.responseState?.request else { return false }
                return reply.summary == nil
            })
            let reopenedB = SessionDetailService(paneId: "%1", hostId: "test-pair", roomStore: roomStore, relayClient: relayClient)
            if case let .replyAfterStop(replyB)? = reopenedB.responseState?.request {
                #expect(replyB.summary == nil, "expected reopened B cleared for \(tag)")
            } else {
                Issue.record("expected empty replyAfterStop on B for \(tag)")
            }
        }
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
