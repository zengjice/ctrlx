#if os(macOS)
    @testable import CtrlxCore
    import AppKit
    import ConcurrencyExtras
    import CtrlxCommon
    import CtrlxEncryption
    import CtrlxNetworking
    import Dependencies
    import Foundation
    import Observation
    import SwiftUI
    import Testing
    @testable import CtrlxServerCore
    @testable import CtrlxServerWorkflows
    @testable import CtrlxServerRuntime
    @testable import CtrlxServerFeature

    @MainActor
    @Suite("Visible pane attention")
    struct VisiblePaneAttentionTests {
        private func makeWindowManager() -> MirrorWindowManager {
            withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
            } operation: {
                let tmux = TmuxService()
                let streams = PaneStreamManager(
                    tmuxService: tmux,
                    controlClientManager: TmuxControlClientManager()
                )
                return MirrorWindowManager(
                    settings: AppSettings(),
                    tmuxService: tmux,
                    paneStreamManager: streams,
                    editorSessionManager: EditorSessionManager()
                )
            }
        }

        private func apply(_ state: AgentState, paneId: String, to manager: MirrorWindowManager) {
            manager.applyState(
                pluginID: "codex", sessionID: "session-\(paneId)",
                state: state, tmuxPane: paneId, projectPath: nil
            )
        }

        @Test("A delayed chat read cannot consume a second completion in the same second", arguments: [nil, "Finished"] as [String?])
        func sameSecondChatReads(summary: String?) {
            let manager = makeWindowManager()
            let identity = WorkspacePaneIdentity(serverID: "10:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let instance = AgentWorkflowInstance(hostID: UUID(), pluginID: "codex", processID: 101, processRuntimeID: "runtime", workspacePane: identity, paneID: "%7", conversationID: "conversation", displayName: "Orbie", workingDirectory: "/tmp", capabilities: nil, readiness: .ready)
            manager.setPaneStatesForPreview([PaneState(paneId: "%7", agentSession: .init(paneId: "%7", pluginID: "codex", processRuntimeID: "runtime"), workspaceIdentity: identity)])
            let first = PluginWorkflowTurn(nativeTurnID: "first", transcriptPath: "/tmp/conversation.jsonl")
            let second = PluginWorkflowTurn(nativeTurnID: "second", transcriptPath: first.transcriptPath)
            manager.applyState(pluginID: "codex", sessionID: instance.conversationID, state: .doneWorking(summary: summary), tmuxPane: "%7", projectPath: nil, receivedAt: Date(timeIntervalSince1970: 100.1), completionTurn: first)
            let firstActivity = manager.lastActivity(for: "%7")
            let staleRead = MarkHandled(expectedInstance: instance, expectedCompletion: first)
            manager.applyState(pluginID: "codex", sessionID: instance.conversationID, state: .working, tmuxPane: "%7", projectPath: nil, receivedAt: Date(timeIntervalSince1970: 100.5))
            #expect(manager.paneStates["%7"]?.agentSession?.completionTurn == nil)
            manager.applyState(pluginID: "codex", sessionID: instance.conversationID, state: .doneWorking(summary: summary), tmuxPane: "%7", projectPath: nil, receivedAt: Date(timeIntervalSince1970: 100.9), completionTurn: second)
            #expect(manager.lastActivity(for: "%7") == firstActivity)
            #expect(!manager.markRoomHandled(paneId: "%7", completion: staleRead))
            #expect(manager.paneStates["%7"]?.agentSession?.state == .doneWorking(summary: summary))
            #expect(manager.markRoomHandled(paneId: "%7", completion: .init(expectedInstance: instance, expectedCompletion: second)))
            #expect(manager.paneStates["%7"]?.agentSession?.state == .idle)
            #expect(!manager.markRoomHandled(paneId: "%7", completion: staleRead))
        }

        @Test("Delayed attention and Yolo actions cannot mutate a replacement pane", arguments: [false, true])
        func replacementPaneActions(restarted: Bool) {
            let manager = makeWindowManager()
            let original = WorkspacePaneIdentity(serverID: "10:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            var replacement = original
            if restarted {
                replacement.serverID = "11:100"
            } else {
                replacement.paneID = UUID()
            }
            manager.setPaneStatesForPreview([PaneState(
                paneId: "%7",
                agentSession: AgentSession(paneId: "%7", pluginID: "codex", state: .doneWorking(summary: "New task")),
                workspaceIdentity: replacement
            )])
            #expect(!manager.setYoloMode(enabled: true, for: "%7", expectedWorkspacePane: original))
            #expect(!manager.markRoomHandled(paneId: "%7", expectedWorkspacePane: original))
            #expect(!manager.isYoloModeEnabled(for: "%7"))
            #expect(manager.paneStates["%7"]?.agentSession?.needsAttention == true)
            #expect(!manager.setYoloMode(enabled: true, for: "%8", expectedWorkspacePane: replacement))
            #expect(manager.paneStates["%8"] == nil)

            // Moving the same physical pane between windows does not retire it.
            var moved = replacement
            moved.windowID = UUID()
            moved.sessionID = UUID()
            #expect(manager.setYoloMode(enabled: true, for: "%7", expectedWorkspacePane: moved))
            #expect(manager.markRoomHandled(paneId: "%7", expectedWorkspacePane: moved))
            #expect(manager.isYoloModeEnabled(for: "%7"))
            #expect(manager.paneStates["%7"]?.agentSession?.state == .idle)
        }

        private func acknowledge(
            _ target: VisiblePaneAttention,
            manager: MirrorWindowManager,
            store: RoomStore? = nil,
            visible: Bool = true,
            active: Bool = true
        ) -> Bool {
            target.markHandledIfNeeded(
                isVisible: visible, isAppActive: active,
                windowManager: manager, remoteStore: store
            )
        }

        @Test("Both visible split sides clear independently; hidden tabs stay unread", arguments: [false, true])
        func splitSides(remote: Bool) {
            let manager = makeWindowManager()
            let store = RoomStore()
            for paneId in ["%1", "%2", "%3"] {
                apply(.doneWorking(summary: "Finished"), paneId: paneId, to: manager)
            }
            store.handleStateUpdate(SessionStateMessage(pairId: "host", paneStates: manager.paneStates))
            func target(_ id: String) -> VisiblePaneAttention {
                remote ? .remote(hostId: "host", paneId: id) : .local(paneId: id)
            }

            // These readers belong to tiles, not the selected left window.
            #expect(acknowledge(target("%1"), manager: manager, store: store))
            #expect(acknowledge(target("%2"), manager: manager, store: store))
            #expect(!acknowledge(target("%3"), manager: manager, store: store, visible: false))
            #expect(target("%1").state(windowManager: manager, remoteStore: store) == .idle)
            #expect(target("%2").state(windowManager: manager, remoteStore: store) == .idle)
            #expect(target("%3").state(windowManager: manager, remoteStore: store)?.needsAttention == true)
            let states = remote ? Array(store.paneStates.values) : Array(manager.paneStates.values)
            #expect(states.pendingSessionCount == 1)
        }

        @Test("A pane's state changes even when the pending total stays the same", arguments: [false, true])
        func sameCountCompletionIsObserved(remote: Bool) {
            let manager = makeWindowManager()
            let store = RoomStore()
            apply(.working, paneId: "%1", to: manager)
            apply(.doneWorking(summary: nil), paneId: "%2", to: manager)
            store.handleStateUpdate(SessionStateMessage(pairId: "host", paneStates: manager.paneStates))
            let target: VisiblePaneAttention = remote ? .remote(hostId: "host", paneId: "%1") : .local(paneId: "%1")
            let before = target.state(windowManager: manager, remoteStore: store)
            let invalidations = LockIsolated(0)
            withObservationTracking {
                _ = target.state(windowManager: manager, remoteStore: store)
            } onChange: {
                invalidations.withValue { $0 += 1 }
            }

            // SwiftUI may coalesce these updates into one render. The total is
            // still one, but the displayed pane changed working → doneWorking.
            apply(.working, paneId: "%2", to: manager)
            apply(.doneWorking(summary: "New completion"), paneId: "%1", to: manager)
            store.handleStateUpdate(SessionStateMessage(pairId: "host", paneStates: manager.paneStates))
            #expect(manager.pendingSessionCount == 1)
            #expect(Array(store.paneStates.values).pendingSessionCount == 1)
            #expect(invalidations.value > 0)
            #expect(before != target.state(windowManager: manager, remoteStore: store))
            #expect(acknowledge(target, manager: manager, store: store))
            let states = remote ? Array(store.paneStates.values) : Array(manager.paneStates.values)
            #expect(states.pendingSessionCount == 0)
        }

        @Test("A remote completion is observed without any local pending-count change")
        func remoteCompletionWithoutLocalActivity() {
            let manager = makeWindowManager()
            let store = RoomStore()
            let fixture = makeWindowManager()
            apply(.working, paneId: "%7", to: fixture)
            store.handleStateUpdate(SessionStateMessage(pairId: "host", paneStates: fixture.paneStates))
            let target = VisiblePaneAttention.remote(hostId: "host", paneId: "%7")
            let before = target.state(windowManager: manager, remoteStore: store)
            let invalidations = LockIsolated(0)
            withObservationTracking {
                _ = target.state(windowManager: manager, remoteStore: store)
            } onChange: {
                invalidations.withValue { $0 += 1 }
            }
            apply(.doneWorking(summary: "Finished"), paneId: "%7", to: fixture)
            store.handleStateUpdate(SessionStateMessage(pairId: "host", paneStates: fixture.paneStates))
            #expect(manager.pendingSessionCount == 0)
            #expect(invalidations.value == 1)
            #expect(before != target.state(windowManager: manager, remoteStore: store))
            #expect(acknowledge(target, manager: manager, store: store))
            #expect(Array(store.paneStates.values).pendingSessionCount == 0)
        }

        @Test("Background completion remains unread until the app becomes active", arguments: [false, true])
        func activation(remote: Bool) {
            let manager = makeWindowManager()
            let store = RoomStore()
            apply(.doneWorking(summary: nil), paneId: "%1", to: manager)
            store.handleStateUpdate(SessionStateMessage(pairId: "host", paneStates: manager.paneStates))
            let target: VisiblePaneAttention = remote ? .remote(hostId: "host", paneId: "%1") : .local(paneId: "%1")
            #expect(!acknowledge(target, manager: manager, store: store, active: false))
            #expect(target.state(windowManager: manager, remoteStore: store)?.needsAttention == true)
            #expect(acknowledge(target, manager: manager, store: store))
            // Repeated activation/mount/state callbacks must not re-send a clear.
            #expect(!acknowledge(target, manager: manager, store: store))
        }

        @Test("Viewing never consumes working, idle, permission, question or plan states", arguments: [
            AgentState.working,
            .idle,
            .awaitingPermission(PermissionRequest(title: "Bash", description: "ls"), requestID: "p"),
            .awaitingReplies(AskUserQuestionRequest(questions: []), requestID: "q"),
            .awaitingPlanApproval(ApprovePlanRequest(title: "Plan", plan: "do it"), requestID: "a"),
        ], [false, true])
        func preservesNonCompletion(state: AgentState, remote: Bool) {
            let manager = makeWindowManager()
            let store = RoomStore()
            apply(state, paneId: "%1", to: manager)
            store.handleStateUpdate(SessionStateMessage(pairId: "host", paneStates: manager.paneStates))
            let target: VisiblePaneAttention = remote ? .remote(hostId: "host", paneId: "%1") : .local(paneId: "%1")
            #expect(!acknowledge(target, manager: manager, store: store))
            #expect(target.state(windowManager: manager, remoteStore: store) == state)
        }

        @Test("Read acknowledgement rechecks the current state, not a stale completion")
        func staleCompletionDoesNotConsumeNewForm() {
            let manager = makeWindowManager()
            let target = VisiblePaneAttention.local(paneId: "%1")
            apply(.doneWorking(summary: nil), paneId: "%1", to: manager)
            #expect(target.state(windowManager: manager, remoteStore: nil)?.needsAttention == true)
            let form = AgentState.awaitingReplies(AskUserQuestionRequest(questions: []), requestID: "new-question")
            apply(form, paneId: "%1", to: manager)
            #expect(!acknowledge(target, manager: manager))
            #expect(target.state(windowManager: manager, remoteStore: nil) == form)
        }

        @Test("Local and multiple remote hosts can reuse the same pane ID")
        func hostIdentity() {
            let manager = makeWindowManager()
            let store = RoomStore()
            apply(.doneWorking(summary: nil), paneId: "%1", to: manager)
            for host in ["host-a", "host-b"] {
                store.handleStateUpdate(SessionStateMessage(pairId: host, paneStates: manager.paneStates))
            }
            let local = VisiblePaneAttention.local(paneId: "%1")
            let first = VisiblePaneAttention.remote(hostId: "host-a", paneId: "%1")
            let second = VisiblePaneAttention.remote(hostId: "host-b", paneId: "%1")
            #expect(first != second)
            #expect(first != local)
            #expect(acknowledge(second, manager: manager, store: store))
            #expect(first.state(windowManager: manager, remoteStore: store)?.needsAttention == true)
            #expect(local.state(windowManager: manager, remoteStore: store)?.needsAttention == true)
            #expect(second.state(windowManager: manager, remoteStore: store) == .idle)
        }

        @Test("Active Mac visible tile synchronously acknowledges completion and suppresses redundant completion notification")
        func activeVisibleTileSuppressesCompletionNotification() {
            let manager = makeWindowManager()
            let tokenA = UUID()
            let tokenB = UUID()
            manager.setVisibleLocalAttentionPane("%1", for: tokenA)
            manager.setVisibleLocalAttentionPane("%2", for: tokenB)

            #expect(!manager.isLocalPaneActivelyViewed("%1", isAppActive: false))
            #expect(manager.isLocalPaneActivelyViewed("%1", isAppActive: true))
            #expect(manager.isLocalPaneActivelyViewed("%2", isAppActive: true))
            #expect(!manager.isLocalPaneActivelyViewed("%3", isAppActive: true))

            apply(.doneWorking(summary: "Finished"), paneId: "%1", to: manager)
            apply(.doneWorking(summary: "Hidden finished"), paneId: "%3", to: manager)

            // Inactive Mac keeps .doneWorking and delivers completion notifications.
            #expect(!manager.acknowledgeLocallyViewedCompletionIfNeeded(paneId: "%1", isAppActive: false))
            #expect(manager.shouldDeliverPluginNotification(formState: .doneWorking(summary: "Finished"), isQuestion: false, paneId: "%1"))

            // Active Mac synchronously marks the visible pane handled and suppresses its completion push.
            #expect(manager.acknowledgeLocallyViewedCompletionIfNeeded(paneId: "%1", isAppActive: true))
            #expect(manager.paneStates["%1"]?.agentSession?.state == .idle)
            #expect(!manager.shouldDeliverPluginNotification(formState: .doneWorking(summary: "Finished"), isQuestion: false, paneId: "%1"))

            // Hidden tabs still keep .doneWorking and deliver completion notifications.
            #expect(!manager.acknowledgeLocallyViewedCompletionIfNeeded(paneId: "%3", isAppActive: true))
            #expect(manager.paneStates["%3"]?.agentSession?.state == .doneWorking(summary: "Hidden finished"))
            #expect(manager.shouldDeliverPluginNotification(formState: .doneWorking(summary: "Hidden finished"), isQuestion: false, paneId: "%3"))

            // Unmounting one split token leaves the sibling visible pane unaffected.
            manager.setVisibleLocalAttentionPane(nil, for: tokenA)
            #expect(!manager.isLocalPaneActivelyViewed("%1", isAppActive: true))
            #expect(manager.isLocalPaneActivelyViewed("%2", isAppActive: true))
        }

        @Test("Blocking forms, questions and bare notifications are never suppressed by local visibility")
        func blockingFormsAndQuestionsAreNotSuppressed() {
            let manager = makeWindowManager()
            let token = UUID()
            manager.setVisibleLocalAttentionPane("%1", for: token)

            let states: [AgentState] = [
                .awaitingPermission(PermissionRequest(title: "Bash", description: "ls"), requestID: "p1"),
                .awaitingReplies(AskUserQuestionRequest(questions: []), requestID: "q1"),
                .awaitingPlanApproval(ApprovePlanRequest(title: "Plan", plan: "ship"), requestID: "a1"),
            ]
            for state in states {
                apply(state, paneId: "%1", to: manager)
                #expect(!manager.acknowledgeLocallyViewedCompletionIfNeeded(paneId: "%1", isAppActive: true))
                #expect(manager.paneStates["%1"]?.agentSession?.state == state)
                #expect(manager.shouldDeliverPluginNotification(formState: state, isQuestion: false, paneId: "%1"))
            }

            apply(.idle, paneId: "%1", to: manager)
            #expect(manager.shouldDeliverPluginNotification(formState: .doneWorking(summary: nil), isQuestion: true, paneId: "%1"))
            #expect(manager.shouldDeliverPluginNotification(formState: nil, isQuestion: false, paneId: "%1"))
            #expect(manager.shouldDeliverPluginNotification(formState: .doneWorking(summary: nil), isQuestion: false, paneId: nil))
        }

        @Test("Host completion acknowledged on active Mac delivers summary and clears consecutive messageless stops without wire bloat")
        func activeVisibleCompletionPreservesViewerLastTurnSummary() {
            let manager = makeWindowManager()
            let token = UUID()
            manager.setVisibleLocalAttentionPane("%1", for: token)

            // Turn 1 starts, finishes with a summary, and has no OTEL telemetry/recap.
            apply(.working, paneId: "%1", to: manager)
            let firstStop = AgentState.doneWorking(summary: "All done.")
            apply(firstStop, paneId: "%1", to: manager)
            #expect(manager.paneStates["%1"]?.recap == nil)
            #expect(manager.acknowledgeLocallyViewedCompletionIfNeeded(paneId: "%1", isAppActive: true))

            let hostPane = manager.paneStates["%1"]
            #expect(hostPane?.agentSession?.state == .idle)
            #expect(manager.pendingSessionCount == 0)
            #expect(!manager.shouldDeliverPluginNotification(formState: firstStop, isQuestion: false, paneId: "%1"))

            // Connected Viewer (including 3.1.50 legacy schema) receives the atomic
            // `.doneWorking(summary)` → `.idle` pair followed by the `.idle` snapshot.
            let connectedStore = RoomStore()
            connectedStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "host",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date()
            ))
            for statusState in [firstStop, hostPane?.agentSession?.state ?? .idle] {
                connectedStore.handleAgentStatus(AgentSessionStatusMessage(
                    pairId: "host",
                    sessionId: "%1",
                    pluginId: "codex",
                    state: statusState,
                    timestamp: Date(),
                    completionTurn: hostPane?.agentSession?.completionTurn
                ))
            }
            #expect(connectedStore.session(for: "%1", hostId: "host")?.state == .idle)
            #expect(connectedStore.lastTurnSummary(for: "%1", hostId: "host") == "All done.")
            #expect(Array(connectedStore.paneStates.values).pendingSessionCount == 0)

            connectedStore.handleStateUpdate(SessionStateMessage(pairId: "host", paneStates: manager.paneStates))
            #expect(connectedStore.session(for: "%1", hostId: "host")?.state == .idle)
            #expect(connectedStore.lastTurnSummary(for: "%1", hostId: "host") == "All done.")
            #expect(Array(connectedStore.paneStates.values).pendingSessionCount == 0)

            // A consecutive completion with no intervening `.working` and no summary
            // clears the previous summary even when Mac acknowledges it immediately.
            let messagelessStop = AgentState.doneWorking(summary: nil)
            apply(messagelessStop, paneId: "%1", to: manager)
            #expect(manager.acknowledgeLocallyViewedCompletionIfNeeded(paneId: "%1", isAppActive: true))
            for statusState in [messagelessStop, manager.paneStates["%1"]?.agentSession?.state ?? .idle] {
                connectedStore.handleAgentStatus(AgentSessionStatusMessage(
                    pairId: "host",
                    sessionId: "%1",
                    pluginId: "codex",
                    state: statusState,
                    timestamp: Date()
                ))
            }
            connectedStore.handleStateUpdate(SessionStateMessage(pairId: "host", paneStates: manager.paneStates))
            #expect(connectedStore.session(for: "%1", hostId: "host")?.state == .idle)
            #expect(connectedStore.lastTurnSummary(for: "%1", hostId: "host") == nil)
            #expect(Array(connectedStore.paneStates.values).pendingSessionCount == 0)

            // Starting a new turn also clears any cached summary.
            apply(firstStop, paneId: "%1", to: manager)
            #expect(manager.acknowledgeLocallyViewedCompletionIfNeeded(paneId: "%1", isAppActive: true))
            for statusState in [firstStop, AgentState.idle] {
                connectedStore.handleAgentStatus(AgentSessionStatusMessage(
                    pairId: "host",
                    sessionId: "%1",
                    pluginId: "codex",
                    state: statusState,
                    timestamp: Date()
                ))
            }
            #expect(connectedStore.lastTurnSummary(for: "%1", hostId: "host") == "All done.")
            apply(.working, paneId: "%1", to: manager)
            connectedStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: "host",
                sessionId: "%1",
                pluginId: "codex",
                state: .working,
                timestamp: Date()
            ))
            #expect(connectedStore.lastTurnSummary(for: "%1", hostId: "host") == nil)

            // Switching to a new conversation clears any end-of-turn recap from the prior session.
            manager.applyRecap(SessionRecap(tokensUsed: 1_000, summary: "Prior session recap"), forPane: "%1")
            #expect(manager.paneStates["%1"]?.recap?.summary == "Prior session recap")
            manager.applyState(
                pluginID: "codex",
                sessionID: "session-next",
                state: .idle,
                tmuxPane: "%1",
                projectPath: "/tmp/project"
            )
            #expect(manager.paneStates["%1"]?.recap == nil)
        }

        @Test("Large unread and handled completion snapshots avoid duplicating summaries and stay within transport limits")
        func largeUnreadAndHandledSnapshotsStayWithinTransportLimit() async throws {
            let manager = makeWindowManager()
            let summary = String(repeating: "x", count: 16 * 1_024)
            for index in 1...32 {
                apply(.doneWorking(summary: summary), paneId: "%\(index)", to: manager)
            }

            let unreadSnapshot = SessionStateMessage(pairId: "host", paneStates: manager.paneStates)
            let unreadPlaintext = try RelayPayloadLimits.encodeFrame(.sessionState(unreadSnapshot))
            #expect(unreadPlaintext.count <= RelayPlaintextCodec.maximumBytes)
            #expect(unreadPlaintext.count < 650_000, "Completion summaries must not be encoded twice in PaneState")

            let transport = RelayPeerTransport()
            let admitted = await transport.enqueue(
                .sessionState(unreadSnapshot),
                waitForForwarding: false,
                encode: { EncryptedPayload(ciphertext: $0, senderKeyId: "k") },
                send: { _ in true }
            ).value
            #expect(admitted)

            for index in 1...32 {
                #expect(manager.markRoomHandled(paneId: "%\(index)"))
            }
            let handledSnapshot = SessionStateMessage(pairId: "host", paneStates: manager.paneStates)
            let handledPlaintext = try RelayPayloadLimits.encodeFrame(.sessionState(handledSnapshot))
            #expect(handledPlaintext.count < 100_000)
        }

        @Test("Missing and disconnected stores are no-ops")
        func missingPane() {
            let manager = makeWindowManager()
            #expect(!acknowledge(.local(paneId: "%missing"), manager: manager))
            #expect(!acknowledge(.remote(hostId: "missing", paneId: "%1"), manager: manager))
        }

        @Test("Unfocused non-key window tile must not register as actively viewed on Mac")
        func unfocusedWindowDoesNotRegisterAsActivelyViewed() async throws {
            _ = NSApplication.shared
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            } operation: {
                let coordinator = AppCoordinator()
                let root = Text("Pane %37")
                    .modifier(VisiblePaneAttentionModifier(paneId: "%37"))
                    .environment(coordinator)
                let hosting = NSHostingView(rootView: root)
                hosting.sizingOptions = []
                let window = NSWindow(
                    contentRect: .init(x: -10_000, y: -10_000, width: 320, height: 200),
                    styleMask: [.titled, .miniaturizable],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = hosting
                window.orderBack(nil)
                defer {
                    window.contentView = nil
                    window.close()
                }
                try await Task.sleep(for: .milliseconds(80))
                #expect(!window.isKeyWindow)
                #expect(!coordinator.windowManager.isLocalPaneActivelyViewed("%37", isAppActive: true))
            }
        }

        @Test("Screen lock, display sleep, and prolonged idle prevent silent local suppression", arguments: [
            "screen-locked",
            "display-asleep",
            "idle-at-threshold",
            "idle-above-threshold",
            "active-below-threshold",
        ])
        func userPresenceGatesLocalCompletionSuppression(scenario: String) {
            let expectedActivelyViewed = scenario == "active-below-threshold"
            let manager = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
                $0[LocalUserPresenceClient.self] = LocalUserPresenceClient(
                    isScreenLockedOrOffConsole: { scenario == "screen-locked" },
                    isDisplayAsleep: { _ in scenario == "display-asleep" },
                    idleSeconds: {
                        switch scenario {
                        case "idle-at-threshold": LocalUserPresenceClient.defaultIdleThreshold
                        case "idle-above-threshold": LocalUserPresenceClient.defaultIdleThreshold + 120
                        case "active-below-threshold": LocalUserPresenceClient.defaultIdleThreshold - 1
                        default: 0
                        }
                    },
                    presenceRecoveryEvents: { AsyncStream { $0.finish() } }
                )
            } operation: {
                let tmux = TmuxService()
                let streams = PaneStreamManager(
                    tmuxService: tmux,
                    controlClientManager: TmuxControlClientManager()
                )
                return MirrorWindowManager(
                    settings: AppSettings(),
                    tmuxService: tmux,
                    paneStreamManager: streams,
                    editorSessionManager: EditorSessionManager()
                )
            }

            let token = UUID()
            manager.setVisibleLocalAttentionPane("%37", for: token, screenNumber: 42)
            #expect(manager.isLocalPaneActivelyViewed("%37", isAppActive: true) == expectedActivelyViewed)

            let completion = AgentState.doneWorking(summary: "Finished")
            apply(completion, paneId: "%37", to: manager)
            let broadcast = manager.preparePluginStatusBroadcast(paneId: "%37", state: completion, isAppActive: true)

            if expectedActivelyViewed {
                #expect(broadcast.followUpState == .idle)
                #expect(manager.paneStates["%37"]?.agentSession?.state == .idle)
                #expect(!manager.shouldDeliverPluginNotification(formState: completion, isQuestion: false, paneId: "%37"))
            } else {
                #expect(broadcast.followUpState == nil)
                #expect(manager.paneStates["%37"]?.agentSession?.state == completion)
                #expect(manager.shouldDeliverPluginNotification(formState: completion, isQuestion: false, paneId: "%37"))
            }
        }

        @Test("Multi-monitor display sleep checks the hosting window's display")
        func multiMonitorDisplaySleepChecksHostingDisplay() {
            let manager = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
                $0[LocalUserPresenceClient.self] = LocalUserPresenceClient(
                    isScreenLockedOrOffConsole: { false },
                    isDisplayAsleep: { screenNumber in screenNumber == 1 },
                    idleSeconds: { 5 },
                    presenceRecoveryEvents: { AsyncStream { $0.finish() } }
                )
            } operation: {
                let tmux = TmuxService()
                let streams = PaneStreamManager(
                    tmuxService: tmux,
                    controlClientManager: TmuxControlClientManager()
                )
                return MirrorWindowManager(
                    settings: AppSettings(),
                    tmuxService: tmux,
                    paneStreamManager: streams,
                    editorSessionManager: EditorSessionManager()
                )
            }

            let asleepWindowToken = UUID()
            let awakeWindowToken = UUID()
            manager.setVisibleLocalAttentionPane("%1", for: asleepWindowToken, screenNumber: 1)
            manager.setVisibleLocalAttentionPane("%2", for: awakeWindowToken, screenNumber: 2)

            #expect(!manager.isLocalPaneActivelyViewed("%1", isAppActive: true))
            #expect(manager.isLocalPaneActivelyViewed("%2", isAppActive: true))

            // Same pane mirrored in both an asleep-display window and an awake-display window stays viewed on the awake display.
            let mirroredAwakeToken = UUID()
            manager.setVisibleLocalAttentionPane("%1", for: mirroredAwakeToken, screenNumber: 2)
            #expect(manager.isLocalPaneActivelyViewed("%1", isAppActive: true))
        }

        @Test("Window snapshot requires key focus, visibility, non-miniaturized, active Space, and unoccluded state")
        func windowSnapshotFocusAndVisibilityRules() {
            let active = LocalAttentionWindowSnapshot(
                isAttachedToWindow: true,
                isKeyWindow: true,
                isVisible: true,
                isMiniaturized: false,
                isOnActiveSpace: true,
                isOccluded: false,
                isViewHidden: false,
                screenNumber: 7
            )
            #expect(active.isActivelyFocusedAndVisible)
            #expect(!LocalAttentionWindowSnapshot.inactive.isActivelyFocusedAndVisible)

            let nonKey = LocalAttentionWindowSnapshot(
                isAttachedToWindow: true, isKeyWindow: false, isVisible: true,
                isMiniaturized: false, isOnActiveSpace: true, isOccluded: false, isViewHidden: false, screenNumber: 7
            )
            let invisible = LocalAttentionWindowSnapshot(
                isAttachedToWindow: true, isKeyWindow: true, isVisible: false,
                isMiniaturized: false, isOnActiveSpace: true, isOccluded: false, isViewHidden: false, screenNumber: 7
            )
            let miniaturized = LocalAttentionWindowSnapshot(
                isAttachedToWindow: true, isKeyWindow: true, isVisible: true,
                isMiniaturized: true, isOnActiveSpace: true, isOccluded: false, isViewHidden: false, screenNumber: 7
            )
            let otherSpace = LocalAttentionWindowSnapshot(
                isAttachedToWindow: true, isKeyWindow: true, isVisible: true,
                isMiniaturized: false, isOnActiveSpace: false, isOccluded: false, isViewHidden: false, screenNumber: 7
            )
            let occluded = LocalAttentionWindowSnapshot(
                isAttachedToWindow: true, isKeyWindow: true, isVisible: true,
                isMiniaturized: false, isOnActiveSpace: true, isOccluded: true, isViewHidden: false, screenNumber: 7
            )
            let hiddenView = LocalAttentionWindowSnapshot(
                isAttachedToWindow: true, isKeyWindow: true, isVisible: true,
                isMiniaturized: false, isOnActiveSpace: true, isOccluded: false, isViewHidden: true, screenNumber: 7
            )
            let detached = LocalAttentionWindowSnapshot(
                isAttachedToWindow: false, isKeyWindow: true, isVisible: true,
                isMiniaturized: false, isOnActiveSpace: true, isOccluded: false, isViewHidden: false, screenNumber: 7
            )

            for snapshot in [nonKey, invisible, miniaturized, otherSpace, occluded, hiddenView, detached] {
                #expect(!snapshot.isActivelyFocusedAndVisible)
            }
        }

        @Test("Returning from idle in an already-focused window clears unread completion for both local and remote terminals", arguments: [false, true])
        func presenceRecoveryClearsUnreadInContinuouslyFocusedWindow(remote: Bool) async throws {
            _ = NSApplication.shared
            let userPresent = LockIsolated(false)
            let activeSubscriptions = LockIsolated(0)
            let continuations = LockIsolated<[UUID: AsyncStream<Void>.Continuation]>([:])
            let remoteMarkHandledCalls = LockIsolated(0)
            let focusedSnapshot = LocalAttentionWindowSnapshot(
                isAttachedToWindow: true,
                isKeyWindow: true,
                isVisible: true,
                isMiniaturized: false,
                isOnActiveSpace: true,
                isOccluded: false,
                isViewHidden: false,
                screenNumber: 7
            )

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[LocalUserPresenceClient.self] = LocalUserPresenceClient(
                    isScreenLockedOrOffConsole: { false },
                    isDisplayAsleep: { _ in false },
                    idleSeconds: { userPresent.value ? 0 : LocalUserPresenceClient.defaultIdleThreshold + 30 },
                    presenceRecoveryEvents: {
                        let id = UUID()
                        return AsyncStream { continuation in
                            continuations.withValue { $0[id] = continuation }
                            activeSubscriptions.withValue { $0 += 1 }
                            continuation.onTermination = { _ in
                                continuations.withValue { _ = $0.removeValue(forKey: id) }
                                activeSubscriptions.withValue { $0 -= 1 }
                            }
                        }
                    }
                )
            } operation: {
                let coordinator = AppCoordinator()
                let remoteConnection: ViewerConnection?
                if remote {
                    let encryption = try await E2EEService()
                    let connection = ViewerConnection(
                        pairedDevice: .init(
                            id: "remote-host",
                            hostName: "Remote Mac",
                            username: "test",
                            partnerPublicKey: encryption.publicKey.base64EncodedString(),
                            partnerPublicKeyId: encryption.keyId
                        ),
                        e2eeService: encryption
                    )
                    let store = RoomStore()
                    coordinator.remoteRoomStore = store
                    let completion = AgentState.doneWorking(summary: "Finished remotely")
                    let remoteState = SessionStateMessage(
                        pairId: "remote-host",
                        paneStates: [
                            "%37": PaneState(
                                paneId: "%37",
                                sessionName: "ctrlx",
                                agentSession: .init(paneId: "%37", pluginID: "codex", state: completion)
                            ),
                        ]
                    )
                    store.handleStateUpdate(remoteState)
                    connection.relayClient.simulateConnectedSessionStateForTesting(remoteState)
                    connection.relayClient.testCommandHandler = { command in
                        if case .markHandled = command.command {
                            remoteMarkHandledCalls.withValue { $0 += 1 }
                        }
                        return .success(for: command.id)
                    }
                    remoteConnection = connection
                } else {
                    apply(.doneWorking(summary: "Finished locally"), paneId: "%37", to: coordinator.windowManager)
                    remoteConnection = nil
                }

                let root = Text("Pane %37")
                    .modifier(VisiblePaneAttentionModifier(
                        paneId: "%37",
                        connection: remoteConnection,
                        overrideWindowSnapshot: focusedSnapshot,
                        isAppActive: { true }
                    ))
                    .environment(coordinator)
                let hosting = NSHostingView(rootView: root)
                hosting.sizingOptions = []
                let window = NSWindow(
                    contentRect: .init(x: -10_000, y: -10_000, width: 320, height: 200),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = hosting
                window.orderBack(nil)
                defer {
                    continuations.withValue { map in
                        for c in map.values {
                            c.finish()
                        }
                        map.removeAll()
                    }
                    window.contentView = nil
                    window.close()
                }

                // Wait until the focused modifier subscribes for user presence recovery.
                let subscribeDeadline = ContinuousClock.now + .seconds(2)
                while activeSubscriptions.value == 0, ContinuousClock.now < subscribeDeadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(activeSubscriptions.value == 1)
                if remote {
                    #expect(coordinator.remoteRoomStore?.paneState(for: "%37", hostId: "remote-host")?.agentSession?.state == .doneWorking(summary: "Finished remotely"))
                    #expect(remoteMarkHandledCalls.value == 0)
                } else {
                    #expect(coordinator.windowManager.paneStates["%37"]?.agentSession?.state == .doneWorking(summary: "Finished locally"))
                }

                // Keep window state completely unchanged; only user activity recovers.
                userPresent.setValue(true)
                for continuation in continuations.value.values {
                    continuation.yield(())
                }

                let clearDeadline = ContinuousClock.now + .seconds(2)
                while ContinuousClock.now < clearDeadline {
                    if remote {
                        if coordinator.remoteRoomStore?.paneState(for: "%37", hostId: "remote-host")?.agentSession?.state == .idle,
                           remoteMarkHandledCalls.value == 1 {
                            break
                        }
                    } else if coordinator.windowManager.paneStates["%37"]?.agentSession?.state == .idle {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }

                if remote {
                    #expect(coordinator.remoteRoomStore?.paneState(for: "%37", hostId: "remote-host")?.agentSession?.state == .idle)
                    #expect(remoteMarkHandledCalls.value == 1)
                } else {
                    #expect(coordinator.windowManager.paneStates["%37"]?.agentSession?.state == .idle)
                }

                let teardownDeadline = ContinuousClock.now + .seconds(2)
                while activeSubscriptions.value > 0, ContinuousClock.now < teardownDeadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(activeSubscriptions.value == 0)
            }
        }

        @Test("Presence recovery does not subscribe or clear blocking forms in a focused window", arguments: [
            AgentState.idle,
            .working,
            .awaitingPermission(PermissionRequest(title: "Bash", description: "ls"), requestID: "p1"),
            .awaitingReplies(AskUserQuestionRequest(questions: []), requestID: "q1"),
            .awaitingPlanApproval(ApprovePlanRequest(title: "Plan", plan: "ship"), requestID: "a1"),
        ])
        func presenceRecoveryPreservesBlockingFormsWithoutSubscribing(state: AgentState) async throws {
            _ = NSApplication.shared
            let subscriptions = LockIsolated(0)
            let focusedSnapshot = LocalAttentionWindowSnapshot(
                isAttachedToWindow: true,
                isKeyWindow: true,
                isVisible: true,
                isMiniaturized: false,
                isOnActiveSpace: true,
                isOccluded: false,
                isViewHidden: false,
                screenNumber: 7
            )

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[LocalUserPresenceClient.self] = LocalUserPresenceClient(
                    isScreenLockedOrOffConsole: { false },
                    isDisplayAsleep: { _ in false },
                    idleSeconds: { LocalUserPresenceClient.defaultIdleThreshold + 30 },
                    presenceRecoveryEvents: {
                        subscriptions.withValue { $0 += 1 }
                        return AsyncStream { $0.finish() }
                    }
                )
            } operation: {
                let coordinator = AppCoordinator()
                apply(state, paneId: "%37", to: coordinator.windowManager)
                let root = Text("Pane %37")
                    .modifier(VisiblePaneAttentionModifier(
                        paneId: "%37",
                        overrideWindowSnapshot: focusedSnapshot,
                        isAppActive: { true }
                    ))
                    .environment(coordinator)
                let hosting = NSHostingView(rootView: root)
                hosting.sizingOptions = []
                let window = NSWindow(
                    contentRect: .init(x: -10_000, y: -10_000, width: 320, height: 200),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = hosting
                window.orderBack(nil)
                defer {
                    window.contentView = nil
                    window.close()
                }
                try await Task.sleep(for: .milliseconds(80))
                #expect(subscriptions.value == 0)
                #expect(coordinator.windowManager.paneStates["%37"]?.agentSession?.state == state)
            }
        }

        @Observable
        @MainActor
        final class SwitchablePaneSelection {
            var paneId: String
            init(paneId: String) {
                self.paneId = paneId
            }
        }

        private struct SwitchablePaneTile: View {
            let selection: SwitchablePaneSelection
            let snapshot: LocalAttentionWindowSnapshot
            var body: some View {
                Text("Pane \(selection.paneId)")
                    .modifier(VisiblePaneAttentionModifier(
                        paneId: selection.paneId,
                        overrideWindowSnapshot: snapshot,
                        isAppActive: { true }
                    ))
            }
        }

        @Test("Switching directly between two unread panes while away clears only the newly displayed pane on recovery")
        func presenceRecoveryTracksDirectSwitchBetweenTwoUnreadPanesWhileAway() async throws {
            _ = NSApplication.shared
            let userPresent = LockIsolated(false)
            let activeSubscriptions = LockIsolated(0)
            let continuations = LockIsolated<[UUID: AsyncStream<Void>.Continuation]>([:])
            let focusedSnapshot = LocalAttentionWindowSnapshot(
                isAttachedToWindow: true,
                isKeyWindow: true,
                isVisible: true,
                isMiniaturized: false,
                isOnActiveSpace: true,
                isOccluded: false,
                isViewHidden: false,
                screenNumber: 7
            )

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[LocalUserPresenceClient.self] = LocalUserPresenceClient(
                    isScreenLockedOrOffConsole: { false },
                    isDisplayAsleep: { _ in false },
                    idleSeconds: { userPresent.value ? 0 : LocalUserPresenceClient.defaultIdleThreshold + 30 },
                    presenceRecoveryEvents: {
                        let id = UUID()
                        return AsyncStream { continuation in
                            continuations.withValue { $0[id] = continuation }
                            activeSubscriptions.withValue { $0 += 1 }
                            continuation.onTermination = { _ in
                                continuations.withValue { _ = $0.removeValue(forKey: id) }
                                activeSubscriptions.withValue { $0 -= 1 }
                            }
                        }
                    }
                )
            } operation: {
                let coordinator = AppCoordinator()
                apply(.doneWorking(summary: "Pane 37 done"), paneId: "%37", to: coordinator.windowManager)
                apply(.doneWorking(summary: "Pane 38 done"), paneId: "%38", to: coordinator.windowManager)
                let selection = SwitchablePaneSelection(paneId: "%37")
                let hosting = NSHostingView(rootView: SwitchablePaneTile(selection: selection, snapshot: focusedSnapshot).environment(coordinator))
                hosting.sizingOptions = []
                let window = NSWindow(
                    contentRect: .init(x: -10_000, y: -10_000, width: 320, height: 200),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = hosting
                window.orderBack(nil)
                defer {
                    continuations.withValue { map in
                        for c in map.values {
                            c.finish()
                        }
                        map.removeAll()
                    }
                    window.contentView = nil
                    window.close()
                }

                let initialDeadline = ContinuousClock.now + .seconds(2)
                while activeSubscriptions.value == 0, ContinuousClock.now < initialDeadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(activeSubscriptions.value == 1)
                let initialIDs = Set(continuations.value.keys)

                // Switch directly from unread %37 to unread %38 while still away.
                selection.paneId = "%38"
                let rekeyDeadline = ContinuousClock.now + .seconds(2)
                while ContinuousClock.now < rekeyDeadline {
                    let currentIDs = Set(continuations.value.keys)
                    if activeSubscriptions.value == 1, !currentIDs.isEmpty, currentIDs.isDisjoint(with: initialIDs) {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(activeSubscriptions.value == 1)

                // Recover presence without focus change: only %38 clears; %37 remains unread.
                userPresent.setValue(true)
                for continuation in continuations.value.values {
                    continuation.yield(())
                }
                let clearDeadline = ContinuousClock.now + .seconds(2)
                while ContinuousClock.now < clearDeadline {
                    if coordinator.windowManager.paneStates["%38"]?.agentSession?.state == .idle {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(coordinator.windowManager.paneStates["%38"]?.agentSession?.state == .idle)
                #expect(coordinator.windowManager.paneStates["%37"]?.agentSession?.state == .doneWorking(summary: "Pane 37 done"))

                let teardownDeadline = ContinuousClock.now + .seconds(2)
                while activeSubscriptions.value > 0, ContinuousClock.now < teardownDeadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(activeSubscriptions.value == 0)
            }
        }
    }
#endif
