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
