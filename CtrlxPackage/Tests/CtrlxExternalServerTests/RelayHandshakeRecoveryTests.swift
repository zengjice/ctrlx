#if os(macOS)
    import ConcurrencyExtras
    import CtrlxEncryption
    import CtrlxNetworking
    import Dependencies
    import DependenciesTestSupport
    import Foundation
    import NIOCore
    import Testing
    import Vapor
    @testable import CtrlxCommon
    @testable import CtrlxExternalServerLib
    @testable import CtrlxServerFeature

    extension EnvSerializedSuites {
        @Suite(.serialized, .dependency(SecretsService.inMemory()), .dependency(RelayCredentials.inMemory()), .dependency(PreferencesService.inMemory()), .dependency(DeviceNameClient(current: { "Test Host" })))
        @MainActor
        struct RelayHandshakeRecoveryTests {
            private func withRelay(_ operation: (HandshakeRelay) async throws -> Void) async throws {
                let version = VersionCompatibility.appVersionOverride
                VersionCompatibility.appVersionOverride = "3.1.51"
                defer { VersionCompatibility.appVersionOverride = version }
                let relay = try await HandshakeRelay.start()
                do {
                    try await operation(relay)
                    await relay.stop()
                } catch {
                    await relay.stop()
                    throw error
                }
            }

            private func wait(_ predicate: () -> Bool) async throws {
                let limit = ContinuousClock.now + .seconds(5)
                while !predicate(), ContinuousClock.now < limit {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(predicate())
            }

            @Test(arguments: [false, true])
            func lostHellosRecoverWithoutReplacingSockets(legacy: Bool) async throws {
                try await withRelay { relay in
                    relay.legacy = legacy
                    relay.failures["pair"] = .hello
                    let pair = try await relay.connectPair("pair")
                    try await wait {
                        relay.discarded > 0 && ((relay.registrations["pair"]?[.host] ?? 0) > 1 || (relay.registrations["pair"]?[.viewer] ?? 0) > 1)
                    }
                    #expect(!pair.host.isViewerConnected && !pair.viewer.isHostConnected)
                    relay.failures.removeValue(forKey: "pair")
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }
                    #expect(relay.opens["pair"]?[.host] == 1 && relay.opens["pair"]?[.viewer] == 1)
                    #expect((relay.registrations["pair"]?[.host] ?? 0) > 1 || (relay.registrations["pair"]?[.viewer] ?? 0) > 1)
                }
            }

            @Test(arguments: ["hello", "registration", "acknowledgement"])
            func persistentHandshakeFailureRebuildsOnlyItsPair(failure: String) async throws {
                try await withRelay { relay in
                    let stable = try await relay.connectPair("stable")
                    try await wait { stable.host.isViewerConnected && stable.viewer.isHostConnected }
                    relay.failures["broken"] = failure == "hello" ? .hello : failure == "registration" ? .registration : .acknowledgement
                    let broken = try await relay.connectPair("broken")
                    try await wait { (relay.opens["broken"]?[.host] ?? 0) > 1 || (relay.opens["broken"]?[.viewer] ?? 0) > 1 }
                    relay.failures.removeValue(forKey: "broken")
                    try await wait { broken.host.state.isConnected && broken.host.isViewerConnected && broken.viewer.isHostConnected }
                    #expect(stable.host.isViewerConnected && stable.viewer.isHostConnected)
                    #expect(relay.opens["stable"]?[.host] == 1 && relay.opens["stable"]?[.viewer] == 1)
                }
            }

            @Test(arguments: [false, true])
            func hostHelloDoesNotFinishUnacknowledgedViewerRegistration(hostDeparts: Bool) async throws {
                try await withRelay { relay in
                    relay.failures["token"] = .viewerAcknowledgement
                    let pair = try await relay.connectPair("token")
                    try await wait { pair.host.state.isConnected && pair.host.isViewerConnected && pair.viewer.isHostConnected }
                    await pair.viewer.sendPushToken("pending-token")
                    #expect(relay.pushTokens["token", default: []].isEmpty)
                    if hostDeparts {
                        try await relay.send(.hostDisconnected, pair: "token", to: .viewer)
                        try await wait { !pair.viewer.isHostConnected }
                    }
                    try await wait { (relay.opens["token"]?[.viewer] ?? 0) > 1 }
                    relay.failures.removeValue(forKey: "token")
                    try await wait { relay.pushTokens["token", default: []].contains("pending-token") }
                    #expect(relay.opens["token"]?[.host] == 1)
                }
            }

            @Test
            func registrationAcknowledgementAfterHostHelloCompletesRecovery() async throws {
                try await withRelay { relay in
                    relay.failures["late-ack"] = .viewerAcknowledgement
                    let pair = try await relay.connectPair("late-ack")
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }
                    await pair.viewer.sendPushToken("pending-token")
                    relay.failures.removeValue(forKey: "late-ack")
                    await pair.viewer.reconnectImmediately()
                    try await wait { relay.pushTokens["late-ack", default: []].contains("pending-token") }
                    try await Task.sleep(for: .milliseconds(700))
                    #expect(pair.viewer.isHostConnected)
                    #expect(relay.opens["late-ack"]?[.viewer] == 1)
                }
            }

            @Test(arguments: [false, true])
            func failedManualViewerReconnectClearsPreviousHostReadiness(rejected: Bool) async throws {
                try await withRelay { relay in
                    let manager = try await ViewerConnectionManager()
                    relay.managers.append(manager)
                    let hosts = try await relay.connectManagedHosts(manager)
                    try await wait { manager.allHostsConnected }
                    let connection = try #require(manager.connection(for: hosts[0].id))
                    relay.failures[hosts[0].id] = rejected ? .viewerRegistrationRejected : .registration
                    await manager.reconnect(to: hosts[0], serverURL: relay.url, deviceId: "viewer", deviceName: "Viewer")
                    try await wait { relay.opens[hosts[0].id]?[.viewer] == 2 }
                    if rejected {
                        try await wait { connection.state == .disconnected }
                    }
                    #expect(!connection.isHostConnected)
                    #expect(connection.relayClient.connectedHostName == nil)
                    #expect(!manager.allHostsConnected)
                    #expect(manager.connection(for: hosts[1].id)?.isHostConnected == true)
                    #expect(relay.opens[hosts[1].id]?[.viewer] == 1)
                    relay.failures.removeValue(forKey: hosts[0].id)
                    if rejected {
                        await manager.reconnect(to: hosts[0], serverURL: relay.url, deviceId: "viewer", deviceName: "Viewer")
                    } else {
                        let registrations = relay.registrations[hosts[0].id]?[.viewer] ?? 0
                        await manager.refresh(pairedHosts: hosts, serverURL: relay.url, deviceId: "viewer", deviceName: "Viewer")
                        try await wait { (relay.registrations[hosts[0].id]?[.viewer] ?? 0) > registrations }
                    }
                    try await wait { manager.allHostsConnected }
                }
            }

            @Test
            func lostPresenceNotificationsCanRecoverFromAuthenticatedHellos() async throws {
                try await withRelay { relay in
                    relay.failures["presence"] = .presence
                    let pair = try await relay.connectPair("presence")
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }
                    #expect(relay.opens["presence"]?[.host] == 1 && relay.opens["presence"]?[.viewer] == 1)
                }
            }

            @Test
            func disconnectedPeerDoesNotCauseSocketChurn() async throws {
                try await withRelay { relay in
                    let pair = try await relay.connectPair("offline")
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }
                    await pair.viewer.disconnect()
                    try await wait { !pair.host.isViewerConnected }
                    await pair.host.reconnectImmediately()
                    try await Task.sleep(for: .milliseconds(700))
                    #expect(pair.host.state.isConnected && !pair.host.isViewerConnected)
                    #expect(relay.opens["offline"]?[.host] == 1)
                    // A later presence notification starts a fresh handshake.
                    await pair.viewer.enableReconnectAndRetry()
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }
                }
            }

            @Test(arguments: [false, true])
            func atomicHandledCompletionPairPreservesOrderingAgainstNextTurn(legacy: Bool) async throws {
                try await withRelay { relay in
                    relay.legacy = legacy
                    let pair = try await relay.connectPair("handled-order")
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }

                    let store = RoomStore()
                    let receivedStates = LockIsolated<[AgentState]>([])
                    pair.viewer.onAgentSessionStatus = { status in
                        receivedStates.withValue { $0.append(status.state) }
                        store.handleAgentStatus(status)
                    }
                    pair.viewer.onSessionState = { state in
                        store.handleStateUpdate(state)
                    }

                    // Enqueue a locally handled `.doneWorking(summary)` → `.idle` pair
                    // immediately followed by a new `.working` turn without awaiting in between.
                    let firstBatch = pair.host.enqueueAgentSessionStatuses(
                        sessionId: "%1",
                        pluginId: "codex",
                        states: [.doneWorking(summary: "First turn."), .idle]
                    )
                    let nextTurn = pair.host.enqueueAgentSessionStatuses(
                        sessionId: "%1",
                        pluginId: "codex",
                        states: [.working]
                    )
                    await firstBatch?.value
                    await nextTurn?.value
                    try await wait { receivedStates.value.count == 3 }
                    #expect(receivedStates.value == [.doneWorking(summary: "First turn."), .idle, .working])
                    #expect(store.session(for: "%1", hostId: "handled-order")?.state == .working)
                    #expect(store.lastTurnSummary(for: "%1", hostId: "handled-order") == nil)

                    // Seed pane at conv-1, then switch to conv-2 whose locally handled
                    // completion arrives ahead of its first conv-2 `.idle` snapshot.
                    let initialPane = PaneState(
                        paneId: "%1",
                        agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle),
                        claudeSessionID: "conv-1"
                    )
                    await pair.host.pushSessionState(SessionStateMessage(pairId: "handled-order", paneStates: ["%1": initialPane]))
                    try await wait { store.paneState(for: "%1", hostId: "handled-order")?.claudeSessionID == "conv-1" }

                    await pair.host.sendAgentSessionStatus(
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .doneWorking(summary: "Second turn."),
                        followUpState: .idle,
                        conversationID: "conv-2"
                    )
                    let idlePane = PaneState(
                        paneId: "%1",
                        agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle),
                        claudeSessionID: "conv-2"
                    )
                    await pair.host.pushSessionState(SessionStateMessage(pairId: "handled-order", paneStates: ["%1": idlePane]))
                    try await wait {
                        receivedStates.value.count == 5
                            && store.paneState(for: "%1", hostId: "handled-order")?.claudeSessionID == "conv-2"
                            && store.session(for: "%1", hostId: "handled-order")?.state == .idle
                            && store.lastTurnSummary(for: "%1", hostId: "handled-order") == "Second turn."
                    }
                    #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                }
            }

            @Test(arguments: [false, true])
            func concurrentRefreshDiscardsPreCompletionSnapshotAndPreservesOtherPanes(legacy: Bool) async throws {
                try await withRelay { relay in
                    relay.legacy = legacy
                    let key = StoredKeyPair.generateNew()
                    let settings = AppSettings()
                    settings.externalServerURL = relay.url.absoluteString
                    let manager = ConnectedViewerManager(settings: settings, e2eeService: E2EEService(keyPair: key), keyPair: key)
                    relay.hostManagers.append(manager)

                    let viewerCrypto = E2EEService(keyPair: .generateNew())
                    let viewer = ViewerRelayClient(handshakeRetryInterval: .seconds(1))
                    relay.viewers.append(viewer)
                    let pairID = "refresh-race"
                    settings.addPairing(.init(
                        id: pairID,
                        deviceName: "Viewer",
                        partnerPublicKey: viewerCrypto.publicKey.base64EncodedString(),
                        partnerPublicKeyId: viewerCrypto.keyId
                    ))

                    let workspace1 = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                    let workspace2 = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                    let hostPanes = LockIsolated<[String: PaneState]>([
                        "%1": PaneState(
                            paneId: "%1",
                            terminalTitle: "Agent",
                            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .working, processRuntimeID: "rt-1"),
                            claudeSessionID: "conv-1",
                            workspaceIdentity: workspace1
                        ),
                        "%2": PaneState(
                            paneId: "%2",
                            terminalTitle: "Initial",
                            agentSession: AgentSession(paneId: "%2", pluginID: "codex", state: .idle, processRuntimeID: "rt-2"),
                            claudeSessionID: "conv-other",
                            workspaceIdentity: workspace2
                        ),
                    ])

                    let gateActive = LockIsolated(false)
                    let gateEntered = LockIsolated(false)
                    let gateContinuation = LockIsolated<AsyncStream<Void>.Continuation?>(nil)
                    defer {
                        gateContinuation.withValue {
                            $0?.finish()
                            $0 = nil
                        }
                    }

                    manager.onSessionStateRequest = {
                        let captured = hostPanes.value
                        if gateActive.value {
                            gateActive.setValue(false)
                            let (stream, continuation) = AsyncStream<Void>.makeStream()
                            gateContinuation.setValue(continuation)
                            gateEntered.setValue(true)
                            for await _ in stream { }
                        }
                        return SessionStateMessage(pairId: "", paneStates: captured)
                    }

                    let store = RoomStore()
                    let receivedSnapshots = LockIsolated<[SessionStateMessage]>([])
                    let receivedStatuses = LockIsolated<[AgentSessionStatusMessage]>([])
                    viewer.onAgentSessionStatus = { status in
                        receivedStatuses.withValue { $0.append(status) }
                        store.handleAgentStatus(status)
                    }
                    viewer.onSessionState = { snapshot in
                        receivedSnapshots.withValue { $0.append(snapshot) }
                        store.handleStateUpdate(snapshot)
                    }

                    await viewer.connect(
                        serverURL: relay.url,
                        pairId: pairID,
                        deviceId: "viewer",
                        deviceName: "Viewer",
                        publicKey: viewerCrypto.publicKey.base64EncodedString(),
                        publicKeyId: viewerCrypto.keyId,
                        e2eeService: viewerCrypto,
                        partnerPublicKey: key.publicKeyData.base64EncodedString(),
                        partnerPublicKeyId: key.keyId
                    )
                    await manager.connectAll()
                    try await wait { manager.allViewersConnected && viewer.isHostConnected }

                    // Wait for the viewer's initial post-handshake snapshot so `%1` is
                    // seeded as `.working` on `conv-1` with no extra seed snapshot in flight.
                    try await wait {
                        !receivedSnapshots.value.isEmpty
                            && store.session(for: "%1", hostId: pairID)?.state == .working
                            && store.paneState(for: "%2", hostId: pairID)?.terminalTitle == "Initial"
                    }

                    // Case 1: Viewer requests a refresh while `%1` is `.working`. Host captures
                    // `.working` and suspends; meanwhile `%1` completes with "New answer" and
                    // Mac auto-acknowledges to `.idle`, while `%2` also updates.
                    let snapshotsBeforeCase1 = receivedSnapshots.value.count
                    gateEntered.setValue(false)
                    gateActive.setValue(true)
                    await viewer.requestSessionState()
                    try await wait { gateEntered.value }

                    hostPanes.withValue { panes in
                        panes["%1"]?.agentSession?.state = .idle
                        panes["%2"]?.terminalTitle = "Updated 1"
                    }
                    await manager.sendAgentSessionStatusToAll(
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .doneWorking(summary: "New answer"),
                        followUpState: .idle,
                        conversationID: "conv-1"
                    )
                    let broadcastCase1 = manager.enqueueSessionStateBroadcast()
                    gateContinuation.withValue {
                        $0?.finish()
                        $0 = nil
                    }
                    await broadcastCase1.value

                    try await wait {
                        receivedStatuses.value.count >= 2
                            && store.paneState(for: "%2", hostId: pairID)?.terminalTitle == "Updated 1"
                            && store.session(for: "%1", hostId: pairID)?.state == .idle
                    }
                    let case1Snapshots = Array(receivedSnapshots.value.dropFirst(snapshotsBeforeCase1))
                    #expect(!case1Snapshots.isEmpty)
                    #expect(case1Snapshots.allSatisfy { $0.paneStates["%1"]?.agentSession?.state == .idle })
                    #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "New answer")
                    #expect(Array(store.paneStates.values).pendingSessionCount == 0)

                    // Case 2: `%1` is unread with "previous answer". Viewer refreshes; Host
                    // captures `.doneWorking("previous answer")` and suspends; meanwhile a
                    // consecutive messageless Stop + auto-idle arrives and `%2` updates again.
                    hostPanes.withValue { panes in
                        panes["%1"]?.agentSession?.state = .doneWorking(summary: "previous answer")
                    }
                    await manager.pushSessionStateToAll()
                    try await wait {
                        store.session(for: "%1", hostId: pairID)?.state == .doneWorking(summary: "previous answer")
                            && store.lastTurnSummary(for: "%1", hostId: pairID) == "previous answer"
                    }

                    let snapshotsBeforeCase2 = receivedSnapshots.value.count
                    gateEntered.setValue(false)
                    gateActive.setValue(true)
                    await viewer.requestSessionState()
                    try await wait { gateEntered.value }

                    hostPanes.withValue { panes in
                        panes["%1"]?.agentSession?.state = .idle
                        panes["%2"]?.terminalTitle = "Updated 2"
                    }
                    await manager.sendAgentSessionStatusToAll(
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .doneWorking(summary: nil),
                        followUpState: .idle,
                        conversationID: "conv-1"
                    )
                    let broadcastCase2 = manager.enqueueSessionStateBroadcast()
                    gateContinuation.withValue {
                        $0?.finish()
                        $0 = nil
                    }
                    await broadcastCase2.value

                    try await wait {
                        receivedStatuses.value.count >= 4
                            && store.paneState(for: "%2", hostId: pairID)?.terminalTitle == "Updated 2"
                            && store.session(for: "%1", hostId: pairID)?.state == .idle
                    }
                    let case2Snapshots = Array(receivedSnapshots.value.dropFirst(snapshotsBeforeCase2))
                    #expect(!case2Snapshots.isEmpty)
                    #expect(case2Snapshots.allSatisfy { $0.paneStates["%1"]?.agentSession?.state == .idle })
                    #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                    #expect(Array(store.paneStates.values).pendingSessionCount == 0)

                    // Case 3: Standalone ConnectedViewer (without ConnectedViewerManager)
                    // also discards a pre-status snapshot and rebuilds fresh without
                    // needing a separate pushSessionState call.
                    let directPair = try await relay.connectPair("direct-refresh")
                    try await wait { directPair.host.isViewerConnected && directPair.viewer.isHostConnected }
                    let directPanes = LockIsolated<[String: PaneState]>([
                        "%1": PaneState(
                            paneId: "%1",
                            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .working, processRuntimeID: "rt-1"),
                            claudeSessionID: "conv-direct",
                            workspaceIdentity: workspace1
                        ),
                    ])
                    let directGateActive = LockIsolated(false)
                    let directGateEntered = LockIsolated(false)
                    let directGateContinuation = LockIsolated<AsyncStream<Void>.Continuation?>(nil)
                    defer {
                        directGateContinuation.withValue {
                            $0?.finish()
                            $0 = nil
                        }
                    }
                    directPair.host.onSessionStateRequest = {
                        let captured = directPanes.value
                        if directGateActive.value {
                            directGateActive.setValue(false)
                            let (stream, continuation) = AsyncStream<Void>.makeStream()
                            directGateContinuation.setValue(continuation)
                            directGateEntered.setValue(true)
                            for await _ in stream { }
                        }
                        return SessionStateMessage(pairId: "direct-refresh", paneStates: captured)
                    }
                    let directStore = RoomStore()
                    let directSnapshots = LockIsolated<[SessionStateMessage]>([])
                    directPair.viewer.onAgentSessionStatus = { status in
                        directStore.handleAgentStatus(status)
                    }
                    directPair.viewer.onSessionState = { snapshot in
                        directSnapshots.withValue { $0.append(snapshot) }
                        directStore.handleStateUpdate(snapshot)
                    }

                    directGateActive.setValue(true)
                    await directPair.viewer.requestSessionState()
                    try await wait { directGateEntered.value }

                    directPanes.withValue { panes in
                        panes["%1"]?.agentSession?.state = .idle
                    }
                    await directPair.host.sendAgentSessionStatus(
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .doneWorking(summary: "Direct answer"),
                        followUpState: .idle,
                        conversationID: "conv-direct"
                    )
                    directGateContinuation.withValue {
                        $0?.finish()
                        $0 = nil
                    }
                    try await wait {
                        !directSnapshots.value.isEmpty
                            && directStore.session(for: "%1", hostId: "direct-refresh")?.state == .idle
                    }
                    #expect(directSnapshots.value.allSatisfy { $0.paneStates["%1"]?.agentSession?.state == .idle })
                    #expect(directStore.lastTurnSummary(for: "%1", hostId: "direct-refresh") == "Direct answer")
                    #expect(Array(directStore.paneStates.values).pendingSessionCount == 0)

                    // Case 4: Host-side `statusGeneration` also discards an in-flight
                    // `.working` snapshot captured while resolving a Codex question once
                    // `.doneWorking` + `.idle` is enqueued, preserving the completion summary.
                    hostPanes.withValue { panes in
                        panes["%1"]?.agentSession?.state = .working
                        panes["%1"]?.agentSession?.pendingQuestionIDs = ["q1"]
                    }
                    await manager.pushSessionStateToAll()
                    try await wait {
                        store.session(for: "%1", hostId: pairID)?.pendingQuestionIDs == ["q1"]
                    }
                    let snapshotsBeforeQuestionRace = receivedSnapshots.value.count
                    hostPanes.withValue { panes in
                        panes["%1"]?.agentSession?.pendingQuestionIDs = nil
                    }
                    gateEntered.setValue(false)
                    gateActive.setValue(true)
                    let resolvedQuestionBroadcast = manager.enqueueSessionStateBroadcast()
                    try await wait { gateEntered.value }

                    hostPanes.withValue { panes in
                        panes["%1"]?.agentSession?.state = .idle
                    }
                    await manager.sendAgentSessionStatusToAll(
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .doneWorking(summary: "Resolved answer"),
                        followUpState: .idle,
                        conversationID: "conv-1"
                    )
                    gateContinuation.withValue {
                        $0?.finish()
                        $0 = nil
                    }
                    await resolvedQuestionBroadcast.value
                    try await wait {
                        receivedSnapshots.value.count > snapshotsBeforeQuestionRace
                            && store.session(for: "%1", hostId: pairID)?.state == .idle
                    }
                    let questionRaceSnapshots = Array(receivedSnapshots.value.dropFirst(snapshotsBeforeQuestionRace))
                    #expect(!questionRaceSnapshots.isEmpty)
                    #expect(questionRaceSnapshots.allSatisfy {
                        $0.paneStates["%1"]?.agentSession?.state == .idle
                            && $0.paneStates["%1"]?.agentSession?.pendingQuestionIDs == nil
                    })
                    #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "Resolved answer")
                    #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                }
            }

            @Test
            func modernConversationSwitchAndWorkingQuestionsPreserveAttribution() async throws {
                try await withRelay { relay in
                    let pairID = "modern-attribution"
                    let pair = try await relay.connectPair(pairID)
                    // Wait for the automatic post-handshake snapshot to finish before installing
                    // the test's request counter so the initial request cannot race into the count.
                    try await wait {
                        pair.host.isViewerConnected
                            && pair.viewer.isHostConnected
                            && pair.viewer.hasReceivedSessionState
                    }

                    let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                    @Sendable
                    func makePane(conversation: String, state: AgentState, activity: TimeInterval, questions: [String]? = nil) -> PaneState {
                        var session = AgentSession(paneId: "%1", pluginID: "codex", state: state, processRuntimeID: "rt-1")
                        session.pendingQuestionIDs = questions
                        return PaneState(
                            paneId: "%1",
                            agentSession: session,
                            lastAgentActivityAt: Date(timeIntervalSince1970: activity),
                            claudeSessionID: conversation,
                            workspaceIdentity: workspace
                        )
                    }

                    let t0 = Date().timeIntervalSince1970.rounded(.down)
                    let liveHostPane = LockIsolated(makePane(conversation: "modern-A", state: .idle, activity: t0))
                    let hostStateRequests = LockIsolated(0)
                    pair.host.onSessionStateRequest = {
                        hostStateRequests.withValue { $0 += 1 }
                        return SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value])
                    }

                    let store = RoomStore()
                    let snapshotCount = LockIsolated(0)
                    pair.viewer.onAgentSessionStatus = { status in
                        store.handleAgentStatus(status)
                    }
                    pair.viewer.onSessionState = { snapshot in
                        snapshotCount.withValue { $0 += 1 }
                        store.handleStateUpdate(snapshot)
                    }

                    // Same-second consecutive completions with `conversationID` clear on
                    // snapshot-only switch to `modern-B` with zero extra state requests.
                    for reply in ["m-first", "m-second"] {
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: reply),
                            conversationID: "modern-A"
                        )
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    }
                    try await wait {
                        store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == "modern-A"
                            && store.session(for: "%1", hostId: pairID)?.state == .idle
                            && store.lastTurnSummary(for: "%1", hostId: pairID) == "m-second"
                    }
                    liveHostPane.setValue(makePane(conversation: "modern-B", state: .idle, activity: t0))
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == "modern-B"
                    }
                    #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                    #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    #expect(hostStateRequests.value == 0)

                    // Same-second `.working` tool calls followed by question-only snapshots
                    // (ask + resolve) update immediately and survive a verified full refresh.
                    let tAsk = Date().timeIntervalSince1970.rounded(.down)
                    let beforeWorking = snapshotCount.value
                    liveHostPane.setValue(makePane(conversation: "modern-B", state: .working, activity: tAsk, questions: nil))
                    for _ in 0..<2 {
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .working,
                            conversationID: "modern-B"
                        )
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    }
                    try await wait { snapshotCount.value >= beforeWorking + 2 }

                    liveHostPane.setValue(makePane(conversation: "modern-B", state: .working, activity: tAsk, questions: ["q1"]))
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        store.session(for: "%1", hostId: pairID)?.pendingQuestionIDs == ["q1"]
                    }
                    #expect(Array(store.paneStates.values).pendingSessionCount == 1)

                    let requestsBeforeRefresh = hostStateRequests.value
                    let snapshotsBeforeRefresh = snapshotCount.value
                    #expect(await pair.viewer.requestSessionState())
                    try await wait {
                        hostStateRequests.value == requestsBeforeRefresh + 1
                            && snapshotCount.value > snapshotsBeforeRefresh
                    }
                    #expect(store.session(for: "%1", hostId: pairID)?.pendingQuestionIDs == ["q1"])
                    #expect(Array(store.paneStates.values).pendingSessionCount == 1)

                    liveHostPane.setValue(makePane(conversation: "modern-B", state: .working, activity: tAsk, questions: nil))
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        store.session(for: "%1", hostId: pairID)?.pendingQuestionIDs == nil
                    }
                    #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                }
            }

            @Test
            func managedViewerCallbacksPreserveWireOrderBetweenStatusAndSessionState() async throws {
                try await withRelay { relay in
                    let manager = try await ViewerConnectionManager()
                    relay.managers.append(manager)
                    let store = RoomStore()
                    var events: [String] = []
                    manager.onAgentSessionStatus = { status in
                        let label = switch status.state {
                        case .doneWorking: "status:done"
                        case .working: "status:working"
                        case .idle: "status:idle"
                        default: "status:other"
                        }
                        events.append(label)
                        store.handleAgentStatus(status)
                    }
                    manager.onSessionState = { snapshot in
                        if let state = snapshot.paneStates["%1"]?.agentSession?.state {
                            events.append(state == .idle ? "snapshot:idle" : "snapshot:other")
                        }
                        store.handleStateUpdate(snapshot)
                    }

                    let hosts = try await relay.connectManagedHosts(manager)
                    try await wait { manager.allHostsConnected }
                    let pairID = hosts[0].id
                    let host = try #require(relay.hosts.first(where: { $0.id == pairID }))
                    let connection = try #require(manager.connection(for: pairID))

                    // End-to-end encrypted wire order: status(.doneWorking) -> snapshot(.idle) -> status(.working).
                    let idlePane = PaneState(
                        paneId: "%1",
                        agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle),
                        claudeSessionID: "conv-1"
                    )
                    let idleSnapshot = SessionStateMessage(pairId: pairID, paneStates: ["%1": idlePane])
                    await host.sendAgentSessionStatus(
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .doneWorking(summary: "Ordered answer"),
                        conversationID: "conv-1"
                    )
                    await host.pushSessionState(idleSnapshot)
                    try await wait {
                        store.session(for: "%1", hostId: pairID)?.state == .idle
                            && store.lastTurnSummary(for: "%1", hostId: pairID) == "Ordered answer"
                    }
                    await host.sendAgentSessionStatus(
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .working,
                        conversationID: "conv-1"
                    )
                    try await wait {
                        store.session(for: "%1", hostId: pairID)?.state == .working
                    }
                    #expect(events == ["status:done", "snapshot:idle", "status:working"])
                    #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)

                    // Same-turn synchronous delivery through ViewerConnectionManager callbacks
                    // must preserve exact FIFO order without a deferred `Task` reordering
                    // `onSessionState` ahead of `onAgentSessionStatus`.
                    events.removeAll()
                    connection.relayClient.onAgentSessionStatus?(AgentSessionStatusMessage(
                        pairId: pairID,
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .doneWorking(summary: "Same-turn answer"),
                        timestamp: Date(),
                        conversationID: "conv-1"
                    ))
                    connection.relayClient.onSessionState?(idleSnapshot)
                    connection.relayClient.onAgentSessionStatus?(AgentSessionStatusMessage(
                        pairId: pairID,
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .working,
                        timestamp: Date(),
                        conversationID: "conv-1"
                    ))
                    #expect(events == ["status:done", "snapshot:idle", "status:working"])
                    #expect(store.session(for: "%1", hostId: pairID)?.state == .working)
                    #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                }
            }

            @Test
            func aLaterManualDisconnectRevokesThePendingReconnect() async throws {
                try await withRelay { relay in
                    let pair = try await relay.connectPair("cancel")
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }
                    let (gate, continuation) = AsyncStream<Void>.makeStream()
                    defer { continuation.finish() }
                    let entered = LockIsolated(false)
                    pair.host.onViewerUnavailable = {
                        entered.setValue(true)
                        for await _ in gate { }
                    }
                    let reconnect = Task { await pair.host.reconnect() }
                    try await wait { entered.value }
                    let disconnect = Task { await pair.host.disconnect() }
                    try await Task.sleep(for: .milliseconds(20))
                    continuation.finish()
                    await reconnect.value
                    await disconnect.value
                    #expect(pair.host.state == .disconnected)
                    #expect(relay.opens["cancel"]?[.host] == 1)
                }
            }

            @Test(arguments: [false, true], [false, true])
            func versionMismatchCancelsHandshakeRecovery(host: Bool, weAreTooOld: Bool) async throws {
                try await withRelay { relay in
                    let previousVersion = VersionCompatibility.appVersionOverride
                    if weAreTooOld {
                        VersionCompatibility.appVersionOverride = "3.1.50"
                    }
                    defer { VersionCompatibility.appVersionOverride = previousVersion }

                    relay.failures["version"] = .hello
                    let pair = try await relay.connectPair("version")
                    try await wait { relay.discarded > 0 }
                    let hello: PeerHelloMessage = weAreTooOld
                        ? .init(appVersion: "3.1.51", minRequiredPartnerVersion: "3.1.51")
                        : .init(appVersion: "3.1.50", minRequiredPartnerVersion: "3.0")
                    let expected: VersionCompatibility.VersionMismatch = weAreTooOld
                        ? .weAreTooOld(required: "3.1.51")
                        : .partnerTooOld(partnerVersion: "3.1.50")
                    try await relay.send(.peerHello(hello), pair: "version", to: host ? .host : .viewer)
                    try await wait { host ? pair.host.versionMismatch != nil : pair.viewer.versionMismatch != nil }
                    #expect((host ? pair.host.versionMismatch : pair.viewer.versionMismatch) == expected)
                    try await Task.sleep(for: .milliseconds(700))
                    #expect(relay.opens["version"]?[host ? .host : .viewer] == 1)
                }
            }

            @Test
            func manualViewerReconnectPreservesOtherHost() async throws {
                try await withRelay { relay in
                    let manager = try await ViewerConnectionManager()
                    relay.managers.append(manager)
                    let hosts = try await relay.connectManagedHosts(manager)
                    try await wait { manager.allHostsConnected }
                    await manager.reconnect(to: hosts[0], serverURL: relay.url, deviceId: "viewer", deviceName: "Viewer")
                    try await wait { manager.allHostsConnected && relay.opens[hosts[0].id]?[.viewer] == 2 }
                    #expect(relay.opens[hosts[1].id]?[.viewer] == 1 && relay.opens[hosts[1].id]?[.host] == 1)
                }
            }

            @Test(arguments: [false, true])
            func refreshRecoversOfflineOrMissingHostWithoutReplacingOnlineHost(missing: Bool) async throws {
                try await withRelay { relay in
                    let manager = try await ViewerConnectionManager()
                    relay.managers.append(manager)
                    let hosts = try await relay.connectManagedHosts(manager)
                    try await wait { manager.allHostsConnected }
                    let registrations = relay.registrations[hosts[1].id]?[.viewer] ?? 0
                    let requests = relay.stateRequests[hosts[0].id] ?? 0
                    if missing {
                        await manager.disconnect(from: hosts[1].id)
                    } else {
                        try await relay.send(.hostDisconnected, pair: hosts[1].id, to: .viewer)
                        try await wait { manager.connection(for: hosts[1].id)?.isHostConnected == false }
                    }
                    await manager.refresh(pairedHosts: hosts, serverURL: relay.url, deviceId: "viewer", deviceName: "Viewer")
                    try await wait { manager.allHostsConnected }
                    #expect(relay.opens[hosts[0].id]?[.viewer] == 1)
                    #expect((relay.registrations[hosts[1].id]?[.viewer] ?? 0) > registrations)
                    #expect(relay.opens[hosts[1].id]?[.viewer] == (missing ? 2 : 1))
                    try await wait { (relay.stateRequests[hosts[0].id] ?? 0) > requests }
                }
            }

            @Test
            func manualHostReconnectPreservesOtherViewer() async throws {
                try await withRelay { relay in
                    let key = StoredKeyPair.generateNew()
                    let settings = AppSettings()
                    settings.externalServerURL = relay.url.absoluteString
                    let manager = ConnectedViewerManager(settings: settings, e2eeService: E2EEService(keyPair: key), keyPair: key)
                    relay.hostManagers.append(manager)
                    for id in ["first", "second"] {
                        let crypto = E2EEService(keyPair: .generateNew())
                        let viewer = ViewerRelayClient(handshakeRetryInterval: .seconds(1))
                        relay.viewers.append(viewer)
                        settings.addPairing(.init(id: id, deviceName: id, partnerPublicKey: crypto.publicKey.base64EncodedString(), partnerPublicKeyId: crypto.keyId))
                        await viewer.connect(
                            serverURL: relay.url, pairId: id, deviceId: "viewer", deviceName: id,
                            publicKey: crypto.publicKey.base64EncodedString(), publicKeyId: crypto.keyId, e2eeService: crypto,
                            partnerPublicKey: key.publicKeyData.base64EncodedString(), partnerPublicKeyId: key.keyId
                        )
                    }
                    await manager.connectAll()
                    try await wait { manager.allViewersConnected && relay.viewers.allSatisfy(\.isHostConnected) }
                    let drops = LockIsolated(0)
                    manager.connection(for: "second")?.onViewerUnavailable = { drops.withValue { $0 += 1 } }
                    await manager.reconnect(to: "first")
                    try await wait { manager.allViewersConnected && relay.opens["first"]?[.host] == 2 }
                    #expect(relay.opens["second"]?[.host] == 1 && relay.opens["second"]?[.viewer] == 1)
                    #expect(drops.value == 0)
                }
            }
        }
    }

    /// One FIFO models registration, lost handshake frames and stale socket closes.
    @MainActor
    final private class HandshakeRelay {
        enum Failure: Sendable { case hello, registration, acknowledgement, presence, viewerAcknowledgement, viewerRegistrationRejected }
        private enum Event: Sendable {
            case open(String, DeviceType, WebSocket)
            case frame(String, DeviceType, WebSocket, Data)
            case close(String, DeviceType, WebSocket)
        }

        private struct Endpoint {
            let socket: WebSocket
            let id = UUID()
            var registered = false
        }

        private struct Key {
            let publicKey: String
            let id: String
            let name: String
        }

        let app: Application
        private(set) var url: URL
        private let continuation: AsyncStream<Event>.Continuation
        private var worker: Task<Void, Never>?
        private var endpoints: [String: [DeviceType: Endpoint]] = [:]
        private var keys: [String: [DeviceType: Key]] = [:]
        var opens: [String: [DeviceType: Int]] = [:]
        var registrations: [String: [DeviceType: Int]] = [:]
        var stateRequests: [String: Int] = [:]
        var pushTokens: [String: [String]] = [:]
        var failures: [String: Failure] = [:]
        var legacy = false
        var discarded = 0
        var hosts: [ConnectedViewer] = []
        var viewers: [ViewerRelayClient] = []
        var managers: [ViewerConnectionManager] = []
        var hostManagers: [ConnectedViewerManager] = []

        private init(app: Application, url: URL, continuation: AsyncStream<Event>.Continuation) {
            self.app = app
            self.url = url
            self.continuation = continuation
        }

        static func start() async throws -> HandshakeRelay {
            let (stream, continuation) = AsyncStream<Event>.makeStream()
            let app = try await Application.make(.testing)
            app.webSocket("api", "ws") { req, socket in
                guard let pair = req.query[String.self, at: "pairId"], let role = req.query[String.self, at: "deviceType"], let type = DeviceType(rawValue: role) else { return }
                continuation.yield(.open(pair, type, socket))
                socket.onText { socket, value in continuation.yield(.frame(pair, type, socket, Data(value.utf8))) }
                socket.onBinary { socket, value in continuation.yield(.frame(pair, type, socket, Data(value.readableBytesView))) }
                socket.onClose.whenComplete { _ in continuation.yield(.close(pair, type, socket)) }
            }
            try await app.asyncBoot()
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try #require(app.http.server.shared.localAddress?.port)
            let relay = try HandshakeRelay(app: app, url: #require(URL(string: "ws://127.0.0.1:\(port)")), continuation: continuation)
            relay.worker = Task { [weak relay] in
                for await event in stream {
                    guard !Task.isCancelled, let relay else { return }
                    do { try await relay.consume(event) }
                    catch let error as ChannelError where error == .ioOnClosedChannel || error == .alreadyClosed { continue }
                    catch { Issue.record("Fixture frame failed: \(error)") }
                }
            }
            return relay
        }

        func connectPair(_ id: String) async throws -> (host: ConnectedViewer, viewer: ViewerRelayClient) {
            let h = E2EEService(keyPair: .generateNew())
            let v = E2EEService(keyPair: .generateNew())
            let host = await connectHost(id, crypto: h, viewer: v)
            let viewer = ViewerRelayClient(handshakeRetryInterval: .milliseconds(150))
            viewers.append(viewer)
            await viewer.connect(serverURL: url, pairId: id, deviceId: "viewer", deviceName: "Viewer", publicKey: v.publicKey.base64EncodedString(), publicKeyId: v.keyId, e2eeService: v, partnerPublicKey: h.publicKey.base64EncodedString(), partnerPublicKeyId: h.keyId)
            return (host, viewer)
        }

        private func connectHost(_ id: String, crypto: E2EEService, viewer: E2EEService) async -> ConnectedViewer {
            let host = ConnectedViewer(pairedViewer: .init(id: id, deviceName: "Viewer", partnerPublicKey: viewer.publicKey.base64EncodedString(), partnerPublicKeyId: viewer.keyId), e2eeService: crypto, handshakeRetryInterval: .milliseconds(150))
            hosts.append(host)
            host.onSessionStateRequest = { [weak self] in
                await self?.snapshot(id) ?? .init(pairId: id, paneStates: [:])
            }
            await host.connect(serverURL: url, deviceId: "host", deviceName: "Host", username: "fixture", publicKey: crypto.publicKey.base64EncodedString(), publicKeyId: crypto.keyId)
            return host
        }

        private func snapshot(_ id: String) -> SessionStateMessage {
            stateRequests[id, default: 0] += 1
            return .init(pairId: id, paneStates: [:])
        }

        func connectManagedHosts(_ manager: ViewerConnectionManager) async throws -> [PairedHost] {
            let viewer = try #require(manager.pairingService)
            var bindings: [PairedHost] = []
            for id in ["first", "second"] {
                let crypto = E2EEService(keyPair: .generateNew())
                _ = await connectHost(id, crypto: crypto, viewer: viewer)
                bindings.append(.init(id: id, hostName: id, username: "fixture", partnerPublicKey: crypto.publicKey.base64EncodedString(), partnerPublicKeyId: crypto.keyId))
            }
            await manager.connectAll(pairedHosts: bindings, serverURL: url, deviceId: "viewer", deviceName: "Viewer")
            return bindings
        }

        func stop() async {
            for manager in hostManagers {
                await manager.disconnectAll()
            }
            for manager in managers {
                await manager.disconnectAll()
            }
            for viewer in viewers {
                await viewer.disconnect()
            }
            for host in hosts {
                await host.disconnect()
            }
            continuation.finish()
            worker?.cancel()
            await worker?.value
            await app.server.shutdown()
            do { try await app.asyncShutdown() } catch { Issue.record("Fixture shutdown failed: \(error)") }
        }

        func send(_ message: WebSocketMessage, pair: String, to type: DeviceType) async throws {
            guard let socket = endpoints[pair]?[type]?.socket, !socket.isClosed else { return }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try await socket.send(raw: encoder.encode(message), opcode: .text)
        }

        private func consume(_ event: Event) async throws {
            switch event {
            case let .open(pair, type, socket):
                let previous = endpoints[pair]?[type]?.socket
                endpoints[pair, default: [:]][type] = .init(socket: socket)
                opens[pair, default: [:]][type, default: 0] += 1
                if let previous, !previous.isClosed {
                    try await previous.close()
                }
            case let .close(pair, type, socket):
                guard endpoints[pair]?[type]?.socket === socket else { return }
                endpoints[pair]?[type] = nil
                try await send(type == .host ? .hostDisconnected : .viewerDisconnected, pair: pair, to: type == .host ? .viewer : .host)
            case let .frame(pair, type, socket, data):
                guard endpoints[pair]?[type]?.socket === socket else { return }
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let message = try decoder.decode(WebSocketMessage.self, from: data)
                switch message {
                case let .registerHost(r):
                    keys[pair, default: [:]][type] = .init(publicKey: r.publicKey, id: r.publicKeyId, name: r.deviceName)
                    try await register(pair, type: type)
                case let .registerViewer(r):
                    keys[pair, default: [:]][type] = .init(publicKey: r.publicKey, id: r.publicKeyId, name: r.deviceName)
                    try await register(pair, type: type)
                case .ping:
                    try await send(.pong, pair: pair, to: type)
                case .requestSessionState:
                    stateRequests[pair, default: 0] += 1
                    try await send(message, pair: pair, to: .host)
                case let .registerPushToken(registration):
                    pushTokens[pair, default: []].append(registration.deviceToken)
                case .encrypted:
                    if failures[pair] == .hello {
                        discarded += 1
                    } else {
                        try await send(message, pair: pair, to: type == .host ? .viewer : .host)
                    }
                default: break
                }
            }
        }

        private func register(_ pair: String, type: DeviceType) async throws {
            registrations[pair, default: [:]][type, default: 0] += 1
            endpoints[pair]?[type]?.registered = true
            guard failures[pair] != .registration else { return }
            if type == .viewer, failures[pair] == .viewerRegistrationRejected {
                try await send(.viewerRegistered(.init(success: false, error: "Registration rejected")), pair: pair, to: type)
                return
            }
            let peer: DeviceType = type == .host ? .viewer : .host
            let key = keys[pair]?[peer]
            if type == .host, failures[pair] != .acknowledgement {
                try await send(.hostRegistered(.init(success: true, viewerDeviceName: key?.name, viewerPublicKey: key?.publicKey, viewerPublicKeyId: key?.id)), pair: pair, to: type)
            } else if type == .viewer, failures[pair] != .acknowledgement, failures[pair] != .viewerAcknowledgement {
                try await send(.viewerRegistered(.init(success: true, hostDeviceName: key?.name, hostPublicKey: key?.publicKey, hostPublicKeyId: key?.id)), pair: pair, to: type)
            }
            guard failures[pair] != .presence else { return }
            for role in [DeviceType.host, .viewer] {
                guard let endpoint = endpoints[pair]?[role], endpoint.registered, let key = keys[pair]?[role] else { continue }
                let hello = ViewerConnectedMessage(publicKey: key.publicKey, publicKeyId: key.id, deviceName: key.name, connectionID: legacy ? nil : endpoint.id)
                try await send(role == .host ? .hostConnected(hello) : .viewerConnected(hello), pair: pair, to: role == .host ? .viewer : .host)
            }
        }
    }
#endif
