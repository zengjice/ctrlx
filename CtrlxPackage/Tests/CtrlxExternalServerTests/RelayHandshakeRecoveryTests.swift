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
                VersionCompatibility.appVersionOverride = "3.1.33"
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
                        Task { @MainActor in
                            receivedStates.withValue { $0.append(status.state) }
                            store.handleAgentStatus(status)
                        }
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
                        Task { @MainActor in
                            receivedStatuses.withValue { $0.append(status) }
                            store.handleAgentStatus(status)
                        }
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
                        Task { @MainActor in
                            directStore.handleAgentStatus(status)
                        }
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
                }
            }

            @Test
            func missingConversationIDDoesNotLoopStateRequestsAndOverlapKeepsNewReply() async throws {
                try await withRelay { relay in
                    let pairID = "legacy-overlap"
                    let pair = try await relay.connectPair(pairID)
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }

                    let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                    @Sendable
                    func makePane(conversation: String?, state: AgentState, activity: TimeInterval) -> PaneState {
                        PaneState(
                            paneId: "%1",
                            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: state, processRuntimeID: "rt-1"),
                            lastAgentActivityAt: Date(timeIntervalSince1970: activity),
                            claudeSessionID: conversation,
                            workspaceIdentity: workspace
                        )
                    }

                    let t0 = Date().timeIntervalSince1970.rounded(.down)
                    let liveHostPane = LockIsolated(makePane(conversation: nil, state: .idle, activity: t0))
                    let hostStateRequests = LockIsolated(0)
                    pair.host.onSessionStateRequest = {
                        hostStateRequests.withValue { $0 += 1 }
                        return SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value])
                    }

                    let store = RoomStore()
                    let snapshotCount = LockIsolated(0)
                    pair.viewer.onAgentSessionStatus = { status in
                        Task { @MainActor in
                            store.handleAgentStatus(status)
                        }
                    }
                    pair.viewer.onSessionState = { snapshot in
                        snapshotCount.withValue { $0 += 1 }
                        store.handleStateUpdate(snapshot)
                    }

                    // Case 1 (P2-11): Missing or empty `claudeSessionID` across consecutive
                    // same-second legacy completions and repeated `.idle` snapshots must NOT
                    // trigger any extra `.requestSessionState()` loop.
                    let requestsAtStart = hostStateRequests.value
                    for missingID in [nil, ""] as [String?] {
                        let baseSnapshots = snapshotCount.value
                        liveHostPane.setValue(makePane(conversation: missingID, state: .idle, activity: t0))
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: "first"),
                            conversationID: nil
                        )
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: "second"),
                            conversationID: nil
                        )
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                        try await wait {
                            snapshotCount.value >= baseSnapshots + 3
                                && store.session(for: "%1", hostId: pairID)?.state == .idle
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == "second"
                        }
                        #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    }
                    try await Task.sleep(for: .milliseconds(100))
                    #expect(hostStateRequests.value == requestsAtStart)

                    // Case 2 (P2-07 `baseline-overlap`): Unread `old-same` -> `new-same` legacy
                    // completion -> TWO identical stale `old-same` `.idle` snapshots (e.g.
                    // overlapping broadcast and refresh) arrive ahead of `new-same` `.idle` ->
                    // "answer-same" must survive with zero extra state requests.
                    let t1 = Date().timeIntervalSince1970.rounded(.down)
                    liveHostPane.setValue(makePane(conversation: "old-same", state: .doneWorking(summary: "earlier-same"), activity: t1))
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == "old-same"
                            && store.lastTurnSummary(for: "%1", hostId: pairID) == "earlier-same"
                    }

                    let snapshotsBeforeOverlap = snapshotCount.value
                    await pair.host.sendAgentSessionStatus(
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .doneWorking(summary: "answer-same"),
                        conversationID: nil
                    )
                    let staleOldIdle = makePane(conversation: "old-same", state: .idle, activity: t1)
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": staleOldIdle]))
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": staleOldIdle]))
                    liveHostPane.setValue(makePane(conversation: "new-same", state: .idle, activity: t1))
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        snapshotCount.value >= snapshotsBeforeOverlap + 3
                            && store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == "new-same"
                            && store.session(for: "%1", hostId: pairID)?.state == .idle
                    }
                    #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "answer-same")
                    #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    #expect(hostStateRequests.value == requestsAtStart)

                    // Subsequent snapshot-only switch off `new-same` to empty `empty-same`
                    // (turn-less 3.1.50 `refreshVerifiedConversation`) must clear "answer-same"
                    // with zero extra state requests.
                    liveHostPane.setValue(makePane(conversation: "empty-same", state: .idle, activity: t1))
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == "empty-same"
                    }
                    #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                    #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    #expect(hostStateRequests.value == requestsAtStart)

                    // Case 2b (P2-09 `baseline-simple` over live Relay): Legacy single turn
                    // (`working -> doneWorking -> idle`) clears its summary on a snapshot-only
                    // switch with zero extra state requests.
                    let tSimple = Date().timeIntervalSince1970.rounded(.down)
                    liveHostPane.setValue(makePane(conversation: "simple-A", state: .working, activity: tSimple))
                    await pair.host.sendAgentSessionStatus(
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .working,
                        conversationID: nil
                    )
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == "simple-A"
                            && store.session(for: "%1", hostId: pairID)?.state == .working
                    }
                    await pair.host.sendAgentSessionStatus(
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .doneWorking(summary: "simple-reply"),
                        conversationID: nil
                    )
                    liveHostPane.setValue(makePane(conversation: "simple-A", state: .idle, activity: tSimple))
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        store.session(for: "%1", hostId: pairID)?.state == .idle
                            && store.lastTurnSummary(for: "%1", hostId: pairID) == "simple-reply"
                    }
                    liveHostPane.setValue(makePane(conversation: "simple-B", state: .idle, activity: tSimple))
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == "simple-B"
                    }
                    #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                    #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    #expect(hostStateRequests.value == requestsAtStart)

                    // Case 3 (New Host control): Same-second consecutive completions WITH
                    // `conversationID` clear "m-second" on a snapshot-only switch to `modern-B`
                    // with zero extra state requests.
                    let t2 = Date().timeIntervalSince1970.rounded(.down)
                    liveHostPane.setValue(makePane(conversation: "modern-A", state: .idle, activity: t2))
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
                    liveHostPane.setValue(makePane(conversation: "modern-B", state: .idle, activity: t2))
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == "modern-B"
                    }
                    #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                    #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    #expect(hostStateRequests.value == requestsAtStart)

                    // Case 4 (P2-12 over live Relay): Two same-second `.working` tool calls
                    // followed by question-only snapshots (ask + resolve, unchanged `.working`
                    // state and unchanged `lastAgentActivityAt`) update immediately and survive refreshes.
                    @Sendable
                    func makeQuestionPane(activity: TimeInterval, questions: [String]?) -> PaneState {
                        var session = AgentSession(paneId: "%1", pluginID: "codex", state: .working, processRuntimeID: "rt-1")
                        session.pendingQuestionIDs = questions
                        return PaneState(
                            paneId: "%1",
                            agentSession: session,
                            lastAgentActivityAt: Date(timeIntervalSince1970: activity),
                            claudeSessionID: "modern-B",
                            workspaceIdentity: workspace
                        )
                    }
                    for convID in ["modern-B", nil] as [String?] {
                        let tAsk = Date().timeIntervalSince1970.rounded(.down)
                        let beforeWorking = snapshotCount.value
                        liveHostPane.setValue(makeQuestionPane(activity: tAsk, questions: nil))
                        for _ in 0..<2 {
                            await pair.host.sendAgentSessionStatus(
                                sessionId: "%1",
                                pluginId: "codex",
                                state: .working,
                                conversationID: convID
                            )
                            await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                        }
                        try await wait { snapshotCount.value >= beforeWorking + 2 }

                        liveHostPane.setValue(makeQuestionPane(activity: tAsk, questions: ["q1"]))
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                        try await wait {
                            store.session(for: "%1", hostId: pairID)?.pendingQuestionIDs == ["q1"]
                        }
                        #expect(Array(store.paneStates.values).pendingSessionCount == 1)
                        _ = await pair.viewer.requestSessionState()
                        #expect(store.session(for: "%1", hostId: pairID)?.pendingQuestionIDs == ["q1"])
                        #expect(Array(store.paneStates.values).pendingSessionCount == 1)

                        let tResolve = Date().timeIntervalSince1970.rounded(.down)
                        let beforeResolve = snapshotCount.value
                        liveHostPane.setValue(makeQuestionPane(activity: tResolve, questions: ["q1"]))
                        for _ in 0..<2 {
                            await pair.host.sendAgentSessionStatus(
                                sessionId: "%1",
                                pluginId: "codex",
                                state: .working,
                                conversationID: convID
                            )
                            await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                        }
                        try await wait { snapshotCount.value >= beforeResolve + 2 }

                        liveHostPane.setValue(makeQuestionPane(activity: tResolve, questions: nil))
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                        try await wait {
                            store.session(for: "%1", hostId: pairID)?.pendingQuestionIDs == nil
                        }
                        #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    }
                }
            }

            @Test
            func legacyCompletionTurnAndResolvedQuestionLagPreserveSummaryAndClearOnSwitch() async throws {
                try await withRelay { relay in
                    let pairID = "legacy-turn-qlag"
                    let pair = try await relay.connectPair(pairID)
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }

                    let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                    @Sendable
                    func makeTurn(_ id: String) -> PluginWorkflowTurn {
                        PluginWorkflowTurn(nativeTurnID: id, transcriptPath: "/tmp/\(id).jsonl")
                    }
                    @Sendable
                    func makePane(
                        conversation: String,
                        state: AgentState,
                        activity: TimeInterval,
                        questions: [String]? = nil,
                        turn: PluginWorkflowTurn? = nil
                    ) -> PaneState {
                        var session = AgentSession(
                            paneId: "%1",
                            pluginID: "codex",
                            state: state,
                            processRuntimeID: "rt-1",
                            completionTurn: turn
                        )
                        session.pendingQuestionIDs = questions
                        return PaneState(
                            paneId: "%1",
                            agentSession: session,
                            lastAgentActivityAt: Date(timeIntervalSince1970: activity),
                            claudeSessionID: conversation,
                            workspaceIdentity: workspace
                        )
                    }

                    let store = RoomStore()
                    let snapshotCount = LockIsolated(0)
                    let hostStateRequests = LockIsolated(0)
                    let liveHostPane = LockIsolated(makePane(conversation: "A", state: .idle, activity: Date().timeIntervalSince1970.rounded(.down)))
                    pair.host.onSessionStateRequest = {
                        hostStateRequests.withValue { $0 += 1 }
                        return SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value])
                    }
                    pair.viewer.onAgentSessionStatus = { status in
                        Task { @MainActor in
                            store.handleAgentStatus(status)
                        }
                    }
                    pair.viewer.onSessionState = { snapshot in
                        snapshotCount.withValue { $0 += 1 }
                        store.handleStateUpdate(snapshot)
                    }

                    let requestsAtStart = hostStateRequests.value

                    // Case 1 (P2-09 `baseline-turn`): Legacy 3.1.50 Host (no `conversationID`)
                    // sends two same-second completions with distinct `completionTurn`s, each
                    // followed by A's `.idle` snapshot preserving `completionTurn`, then a
                    // snapshot-only switch to B (`turn == nil`) clears "second".
                    let tTurn = Date().timeIntervalSince1970.rounded(.down)
                    let turn1 = makeTurn("relay-turn-1")
                    let turn2 = makeTurn("relay-turn-2")
                    for (reply, turn) in [("first", turn1), ("second", turn2)] {
                        let before = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: reply),
                            completionTurn: turn,
                            conversationID: nil
                        )
                        liveHostPane.setValue(makePane(conversation: "A", state: .idle, activity: tTurn, turn: turn))
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                        try await wait {
                            snapshotCount.value > before
                                && store.session(for: "%1", hostId: pairID)?.state == .idle
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == reply
                        }
                    }
                    liveHostPane.setValue(makePane(conversation: "B", state: .idle, activity: tTurn, turn: nil))
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == "B"
                    }
                    #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                    #expect(Array(store.paneStates.values).pendingSessionCount == 0)

                    // Case 2 (P2-07 `baseline-turn-overlap`): Two delayed `old-same .idle`
                    // snapshots carrying `turnOld` ahead of `new-same .idle` carrying `turnNew`
                    // preserve "answer-same" and confirm `new-same`.
                    let tOverlap = Date().timeIntervalSince1970.rounded(.down)
                    let turnOld = makeTurn("relay-turn-old")
                    let turnNew = makeTurn("relay-turn-new")
                    liveHostPane.setValue(makePane(conversation: "old-same", state: .doneWorking(summary: "earlier"), activity: tOverlap, turn: turnOld))
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == "old-same"
                    }

                    let beforeOverlap = snapshotCount.value
                    await pair.host.sendAgentSessionStatus(
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .doneWorking(summary: "answer-same"),
                        completionTurn: turnNew,
                        conversationID: nil
                    )
                    let staleOld = makePane(conversation: "old-same", state: .idle, activity: tOverlap, turn: turnOld)
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": staleOld]))
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": staleOld]))
                    liveHostPane.setValue(makePane(conversation: "new-same", state: .idle, activity: tOverlap, turn: turnNew))
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        snapshotCount.value >= beforeOverlap + 3
                            && store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == "new-same"
                    }
                    #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "answer-same")
                    #expect(Array(store.paneStates.values).pendingSessionCount == 0)

                    // Case 3 (P2-13 over live Relay): `.working` with pending question `q1` ->
                    // same-second `.doneWorking("answer-qlag")` -> late `.working` snapshot
                    // with `q1` resolved (`questions == nil`) -> final `.idle` snapshot keeps
                    // "answer-qlag" and clears `q1`.
                    let tLag = Date().timeIntervalSince1970.rounded(.down)
                    let turnLag = makeTurn("relay-turn-lag")
                    liveHostPane.setValue(makePane(conversation: "Q", state: .working, activity: tLag, questions: ["q1"]))
                    await pair.host.sendAgentSessionStatus(
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .working,
                        conversationID: nil
                    )
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        store.session(for: "%1", hostId: pairID)?.pendingQuestionIDs == ["q1"]
                    }

                    let beforeLag = snapshotCount.value
                    await pair.host.sendAgentSessionStatus(
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .doneWorking(summary: "answer-qlag"),
                        completionTurn: turnLag,
                        conversationID: nil
                    )
                    // Late resolved-question `.working` snapshot arrives before `.idle`.
                    await pair.host.pushSessionState(SessionStateMessage(
                        pairId: pairID,
                        paneStates: ["%1": makePane(conversation: "Q", state: .working, activity: tLag, questions: nil)]
                    ))
                    liveHostPane.setValue(makePane(conversation: "Q", state: .idle, activity: tLag, questions: nil, turn: turnLag))
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        snapshotCount.value >= beforeLag + 2
                            && store.session(for: "%1", hostId: pairID)?.state == .idle
                    }
                    #expect(store.session(for: "%1", hostId: pairID)?.pendingQuestionIDs == nil)
                    #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "answer-qlag")
                    #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    #expect(hostStateRequests.value == requestsAtStart)

                    // Case 4 (P2-09 `baseline-anon-recap` over live Relay): Legacy 3.1.50 Host
                    // omitting BOTH `conversationID` and `completionTurn`, but carrying positive
                    // telemetry `recap` ("first" -> "second") on A's `.idle` snapshots, confirms
                    // A and clears "second" on snapshot-only switch to B (`recap == nil`).
                    let tRecap = Date().timeIntervalSince1970.rounded(.down)
                    @Sendable
                    func makeRecapPane(conversation: String, state: AgentState, recapSummary: String?) -> PaneState {
                        PaneState(
                            paneId: "%1",
                            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: state, processRuntimeID: "rt-1"),
                            lastAgentActivityAt: Date(timeIntervalSince1970: tRecap),
                            claudeSessionID: conversation,
                            recap: recapSummary.map { SessionRecap(tokensUsed: 1_000, summary: $0) },
                            workspaceIdentity: workspace
                        )
                    }
                    liveHostPane.setValue(makeRecapPane(conversation: "recap-A", state: .working, recapSummary: nil))
                    await pair.host.sendAgentSessionStatus(
                        sessionId: "%1",
                        pluginId: "codex",
                        state: .working,
                        conversationID: nil
                    )
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == "recap-A"
                            && store.session(for: "%1", hostId: pairID)?.state == .working
                    }
                    for reply in ["first", "second"] {
                        let before = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: reply),
                            conversationID: nil
                        )
                        liveHostPane.setValue(makeRecapPane(conversation: "recap-A", state: .idle, recapSummary: reply))
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                        try await wait {
                            snapshotCount.value > before
                                && store.session(for: "%1", hostId: pairID)?.state == .idle
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == reply
                        }
                    }
                    liveHostPane.setValue(makeRecapPane(conversation: "recap-B", state: .idle, recapSummary: nil))
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                    try await wait {
                        store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == "recap-B"
                    }
                    #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                    #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    #expect(hostStateRequests.value == requestsAtStart)

                    // Case 5 (P2-09 `baseline-anon` & `baseline-repeat-recap` over live Relay):
                    // Legacy 3.1.50 Host with no `conversationID` and no `completionTurn`:
                    // (a) no recap at all ("first" -> "second"), and (b) identical text "Done"
                    // with growing token usage (100 -> 200), both clear on snapshot-only switch.
                    for (tag, turns) in [
                        ("anon", [("first", nil as SessionRecap?), ("second", nil as SessionRecap?)]),
                        ("repeat", [
                            ("Done", SessionRecap(tokensUsed: 100, summary: "Done")),
                            ("Done", SessionRecap(tokensUsed: 200, summary: "Done")),
                        ]),
                    ] {
                        let convA = "\(tag)-A"
                        let convB = "\(tag)-B"
                        @Sendable
                        func makeCasePane(conversation: String, state: AgentState, activity: TimeInterval, recap: SessionRecap?) -> PaneState {
                            PaneState(
                                paneId: "%1",
                                agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: state, processRuntimeID: "rt-1"),
                                lastAgentActivityAt: Date(timeIntervalSince1970: activity),
                                claudeSessionID: conversation,
                                recap: recap,
                                workspaceIdentity: workspace
                            )
                        }
                        let tStart = Date().timeIntervalSince1970.rounded(.down)
                        liveHostPane.setValue(makeCasePane(conversation: convA, state: .working, activity: tStart, recap: nil))
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .working,
                            conversationID: nil
                        )
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == convA
                                && store.session(for: "%1", hostId: pairID)?.state == .working
                        }
                        var latestActivity = tStart
                        for (reply, recap) in turns {
                            let before = snapshotCount.value
                            let tTurn = Date().timeIntervalSince1970.rounded(.down)
                            latestActivity = max(latestActivity, tTurn)
                            await pair.host.sendAgentSessionStatus(
                                sessionId: "%1",
                                pluginId: "codex",
                                state: .doneWorking(summary: reply),
                                conversationID: nil
                            )
                            let updatedPane = makeCasePane(conversation: convA, state: .idle, activity: latestActivity, recap: recap)
                            liveHostPane.setValue(updatedPane)
                            await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                            try await wait {
                                snapshotCount.value > before
                                    && store.session(for: "%1", hostId: pairID)?.state == .idle
                                    && store.lastTurnSummary(for: "%1", hostId: pairID) == reply
                            }
                        }
                        let switchedPane = makeCasePane(conversation: convB, state: .idle, activity: latestActivity, recap: nil)
                        liveHostPane.setValue(switchedPane)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": liveHostPane.value]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == convB
                        }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                        #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                        #expect(hostStateRequests.value == requestsAtStart)
                    }
                }
            }

            @Test
            func viewerInFlightRefreshAnnotationPreservesNewReplyWhileRolloverClearsOnSwitch() async throws {
                try await withRelay { relay in
                    let pairID = "legacy-read-refresh"
                    let pair = try await relay.connectPair(pairID)
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }

                    let workspace = WorkspacePaneIdentity(
                        serverID: "server",
                        sessionID: UUID(),
                        windowID: UUID(),
                        paneID: UUID()
                    )
                    @Sendable
                    func makePane(
                        conversation: String,
                        state: AgentState,
                        activity: TimeInterval,
                        turn: PluginWorkflowTurn? = nil
                    ) -> PaneState {
                        PaneState(
                            paneId: "%1",
                            agentSession: AgentSession(
                                paneId: "%1",
                                pluginID: "codex",
                                state: state,
                                processRuntimeID: "rt-1",
                                completionTurn: turn
                            ),
                            lastAgentActivityAt: Date(timeIntervalSince1970: activity),
                            claudeSessionID: conversation,
                            workspaceIdentity: workspace
                        )
                    }
                    func waitForFreshSecondHeadroom() async throws {
                        let frac = Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1)
                        if frac > 0.65 {
                            try await Task.sleep(for: .milliseconds(Int((1.05 - frac) * 1_000)))
                        }
                    }

                    let store = RoomStore()
                    let snapshotCount = LockIsolated(0)
                    let statusCount = LockIsolated(0)
                    let lastAnnotatedPaneIDs = LockIsolated<Set<String>>([])
                    let delayedGate = LockIsolated<AsyncStream<Void>?>(nil)
                    let delayedEntered = LockIsolated(false)
                    let liveHostPane = LockIsolated(makePane(conversation: "init", state: .idle, activity: Date().timeIntervalSince1970.rounded(.down)))

                    pair.host.onSessionStateRequest = {
                        let capturedPane = liveHostPane.value
                        let gate: AsyncStream<Void>? = delayedGate.withValue { current in
                            defer { current = nil }
                            return current
                        }
                        if let gate {
                            delayedEntered.setValue(true)
                            for await _ in gate { }
                        }
                        return SessionStateMessage(pairId: pairID, paneStates: ["%1": capturedPane])
                    }
                    pair.viewer.onAgentSessionStatus = { status in
                        Task { @MainActor in
                            store.handleAgentStatus(status)
                            statusCount.withValue { $0 += 1 }
                        }
                    }
                    pair.viewer.onSessionState = { snapshot in
                        lastAnnotatedPaneIDs.setValue(snapshot.mayPredateRecentStatusPaneIDs)
                        snapshotCount.withValue { $0 += 1 }
                        store.handleStateUpdate(snapshot)
                    }

                    // Let ViewerRelayClient's 1-second startup registration retry finish
                    // its full peerHello -> requestSessionState -> snapshot round trip
                    // before counting per-case `.requestSessionState` frames.
                    try await wait { pair.viewer.hasReceivedSessionState }
                    let snapshotsBeforeRetry = snapshotCount.value
                    try await wait {
                        (relay.registrations[pairID]?[.viewer] ?? 0) >= 2
                            && snapshotCount.value > snapshotsBeforeRetry
                            && pair.viewer.isHostConnected
                    }
                    var expectedRelayRequests = relay.stateRequests[pairID] ?? 0

                    // Cases 1–3 (P2-07 `same`, `priorTurn`, `later` over real ViewerRelayClient
                    // in-flight `requestSessionState()`): delayed A `.idle` snapshot arrives after
                    // unattributed B `.doneWorking("answer")`, is annotated for "%1", and must NOT
                    // steal B's reply when B `.idle` arrives.
                    for (label, gap, priorTurn) in [("same", 0, false), ("priorTurn", 0, true), ("later", 1, false)] {
                        try await waitForFreshSecondHeadroom()
                        let tNow = Date().timeIntervalSince1970.rounded(.down)
                        let tOld = tNow - TimeInterval(gap)
                        let oldID = "old-\(label)"
                        let newID = "new-\(label)"
                        let emptyID = "empty-\(label)"
                        let turnA = priorTurn ? PluginWorkflowTurn(nativeTurnID: "turn-\(label)", transcriptPath: "/tmp/\(label).jsonl") : nil

                        let oldWorking = makePane(conversation: oldID, state: .working, activity: tOld - 1)
                        liveHostPane.setValue(oldWorking)
                        await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .working, conversationID: nil)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldWorking]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == oldID
                                && store.session(for: "%1", hostId: pairID)?.state == .working
                        }

                        let beforeRead = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: "earlier-\(label)"),
                            completionTurn: turnA,
                            conversationID: nil
                        )
                        let oldRead = makePane(conversation: oldID, state: .idle, activity: tOld, turn: turnA)
                        liveHostPane.setValue(oldRead)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldRead]))
                        try await wait {
                            snapshotCount.value > beforeRead
                                && store.session(for: "%1", hostId: pairID)?.state == .idle
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == "earlier-\(label)"
                        }

                        let (gate, release) = AsyncStream<Void>.makeStream()
                        defer { release.finish() }
                        delayedEntered.setValue(false)
                        delayedGate.setValue(gate)
                        expectedRelayRequests += 1
                        let sent = await pair.viewer.requestSessionState()
                        #expect(sent)
                        try await wait { delayedEntered.value }

                        let beforeStatus = statusCount.value
                        let beforeDelayed = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: "answer-\(label)"),
                            conversationID: nil
                        )
                        try await wait {
                            statusCount.value > beforeStatus
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == "answer-\(label)"
                        }

                        // Release the delayed pre-status A `.idle` refresh response.
                        release.finish()
                        try await wait { snapshotCount.value > beforeDelayed }
                        #expect(lastAnnotatedPaneIDs.value.contains("%1"))
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "answer-\(label)")

                        let newRead = makePane(conversation: newID, state: .idle, activity: tNow)
                        liveHostPane.setValue(newRead)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": newRead]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == newID
                        }
                        #expect(lastAnnotatedPaneIDs.value.isEmpty)
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "answer-\(label)")
                        #expect(Array(store.paneStates.values).pendingSessionCount == 0)

                        // Subsequent refresh keeps B's reply; switch to empty C clears it.
                        let beforeRefresh = snapshotCount.value
                        expectedRelayRequests += 1
                        _ = await pair.viewer.requestSessionState()
                        try await wait { snapshotCount.value > beforeRefresh }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "answer-\(label)")

                        let emptyPane = makePane(conversation: emptyID, state: .idle, activity: tNow)
                        liveHostPane.setValue(emptyPane)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": emptyPane]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == emptyID
                        }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                        #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    }

                    // Case 4 (P2-09 `roll` over live Relay): without an in-flight refresh, a
                    // second completion whose Host activity stayed at `tRoll` while the status
                    // timestamp rolled over to `tRoll + 1` still confirms A and clears on B.
                    try await waitForFreshSecondHeadroom()
                    let tNowRoll = Date().timeIntervalSince1970.rounded(.down)
                    let tRoll = tNowRoll - 1

                    let rollWorking = makePane(conversation: "roll-A", state: .working, activity: tRoll - 1)
                    liveHostPane.setValue(rollWorking)
                    await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .working, conversationID: nil)
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": rollWorking]))
                    try await wait {
                        store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == "roll-A"
                            && store.session(for: "%1", hostId: pairID)?.state == .working
                    }

                    for reply in ["first-roll", "second-roll"] {
                        let before = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: reply),
                            conversationID: nil
                        )
                        let rollRead = makePane(conversation: "roll-A", state: .idle, activity: tRoll)
                        liveHostPane.setValue(rollRead)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": rollRead]))
                        try await wait {
                            snapshotCount.value > before
                                && store.session(for: "%1", hostId: pairID)?.state == .idle
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == reply
                        }
                        #expect(lastAnnotatedPaneIDs.value.isEmpty)
                    }

                    let rollSwitched = makePane(conversation: "roll-B", state: .idle, activity: tRoll)
                    liveHostPane.setValue(rollSwitched)
                    await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": rollSwitched]))
                    try await wait {
                        store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == "roll-B"
                    }
                    #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                    #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    #expect((relay.stateRequests[pairID] ?? 0) == expectedRelayRequests)
                }
            }

            @Test
            func viewerRefreshRepeatAAndHostBroadcastOverlapAttributeSummary() async throws {
                try await withRelay { relay in
                    let pairID = "legacy-overlap-both"
                    let pair = try await relay.connectPair(pairID)
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }

                    let workspace = WorkspacePaneIdentity(
                        serverID: "server",
                        sessionID: UUID(),
                        windowID: UUID(),
                        paneID: UUID()
                    )
                    @Sendable
                    func makePane(
                        conversation: String,
                        state: AgentState,
                        activity: TimeInterval,
                        turn: PluginWorkflowTurn? = nil,
                        recap: SessionRecap? = nil,
                        telemetry: SessionTelemetry? = nil,
                        cliSessionState: CLIRoomState? = nil
                    ) -> PaneState {
                        var pane = PaneState(
                            paneId: "%1",
                            agentSession: AgentSession(
                                paneId: "%1",
                                pluginID: "codex",
                                state: state,
                                processRuntimeID: "rt-1",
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
                    func waitForFreshSecondHeadroom() async throws {
                        let frac = Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1)
                        if frac > 0.65 {
                            try await Task.sleep(for: .milliseconds(Int((1.05 - frac) * 1_000)))
                        }
                    }

                    let store = RoomStore()
                    let snapshotCount = LockIsolated(0)
                    let statusCount = LockIsolated(0)
                    let lastAnnotatedPaneIDs = LockIsolated<Set<String>>([])
                    let delayedGate = LockIsolated<AsyncStream<Void>?>(nil)
                    let delayedEntered = LockIsolated(false)
                    let liveHostPane = LockIsolated(makePane(conversation: "init", state: .idle, activity: Date().timeIntervalSince1970.rounded(.down)))

                    pair.host.onSessionStateRequest = {
                        let capturedPane = liveHostPane.value
                        let gate: AsyncStream<Void>? = delayedGate.withValue { current in
                            defer { current = nil }
                            return current
                        }
                        if let gate {
                            delayedEntered.setValue(true)
                            for await _ in gate { }
                        }
                        return SessionStateMessage(pairId: pairID, paneStates: ["%1": capturedPane])
                    }
                    pair.viewer.onAgentSessionStatus = { status in
                        Task { @MainActor in
                            store.handleAgentStatus(status)
                            statusCount.withValue { $0 += 1 }
                        }
                    }
                    pair.viewer.onSessionState = { snapshot in
                        lastAnnotatedPaneIDs.setValue(snapshot.mayPredateRecentStatusPaneIDs)
                        snapshotCount.withValue { $0 += 1 }
                        store.handleStateUpdate(snapshot)
                    }

                    // Let ViewerRelayClient's 1-second startup registration retry finish
                    // its full peerHello -> requestSessionState -> snapshot round trip
                    // before counting per-case `.requestSessionState` frames.
                    try await wait { pair.viewer.hasReceivedSessionState }
                    let snapshotsBeforeRetry = snapshotCount.value
                    try await wait {
                        (relay.registrations[pairID]?[.viewer] ?? 0) >= 2
                            && snapshotCount.value > snapshotsBeforeRetry
                            && pair.viewer.isHostConnected
                    }
                    var expectedRelayRequests = relay.stateRequests[pairID] ?? 0

                    // Part 1 (P2-07): Host-initiated unsolicited broadcasts (`hostLater`, `metaSame`,
                    // `metaLater`) arrive without any Viewer `requestSessionState()`. B's advancing
                    // activity (gap 1) or A's stale `cliSessionState == .waiting` prevents A from
                    // stealing B's reply; C clears B's confirmed reply.
                    for (label, gap, cliOverride) in [
                        ("hostLater", 1, nil as CLIRoomState?),
                        ("metaSame", 0, CLIRoomState.waiting),
                        ("metaLater", 1, CLIRoomState.waiting),
                    ] {
                        try await waitForFreshSecondHeadroom()
                        let tNow = Date().timeIntervalSince1970.rounded(.down)
                        let tOld = tNow - TimeInterval(gap)
                        let oldID = "old-\(label)"
                        let newID = "new-\(label)"
                        let emptyID = "empty-\(label)"

                        let oldWorking = makePane(conversation: oldID, state: .working, activity: tOld - 1)
                        liveHostPane.setValue(oldWorking)
                        await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .working, conversationID: nil)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldWorking]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == oldID
                                && store.session(for: "%1", hostId: pairID)?.state == .working
                        }

                        let beforeRead = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: "earlier-\(label)"),
                            conversationID: nil
                        )
                        let oldRead = makePane(conversation: oldID, state: .idle, activity: tOld)
                        liveHostPane.setValue(oldRead)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldRead]))
                        try await wait {
                            snapshotCount.value > beforeRead
                                && store.session(for: "%1", hostId: pairID)?.state == .idle
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == "earlier-\(label)"
                        }

                        // B completes while an unsolicited Host broadcast of A is still in flight.
                        let beforeStatus = statusCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: "answer-\(label)"),
                            conversationID: nil
                        )
                        try await wait {
                            statusCount.value > beforeStatus
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == "answer-\(label)"
                        }

                        let beforeDelayed = snapshotCount.value
                        let delayedBroadcast = makePane(conversation: oldID, state: .idle, activity: tOld, cliSessionState: cliOverride)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": delayedBroadcast]))
                        try await wait { snapshotCount.value > beforeDelayed }
                        #expect(lastAnnotatedPaneIDs.value.isEmpty)

                        let newRead = makePane(conversation: newID, state: .idle, activity: tNow)
                        liveHostPane.setValue(newRead)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": newRead]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == newID
                        }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "answer-\(label)")
                        #expect(Array(store.paneStates.values).pendingSessionCount == 0)

                        let beforeRefresh = snapshotCount.value
                        expectedRelayRequests += 1
                        _ = await pair.viewer.requestSessionState()
                        try await wait { snapshotCount.value > beforeRefresh }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "answer-\(label)")

                        let emptyPane = makePane(conversation: emptyID, state: .idle, activity: tNow)
                        liveHostPane.setValue(emptyPane)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": emptyPane]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == emptyID
                        }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                        #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    }

                    // Part 2 (P2-09): Viewer in-flight refresh overlaps a second completion on the
                    // SAME conversation A (`viewerSame`, `viewerLater`, `viewerTurn`, `viewerRecap`
                    // with untouched turn-1 recap). The real post-read A `.idle` confirms A, and
                    // silent switch to empty B clears A's summary even without an extra refresh.
                    for (label, gap, priorTurn, staleRecap) in [
                        ("viewerSame", 0, false, false),
                        ("viewerLater", 1, false, false),
                        ("viewerTurn", 0, true, false),
                        ("viewerRecap", 0, false, true),
                    ] {
                        try await waitForFreshSecondHeadroom()
                        let tNow = Date().timeIntervalSince1970.rounded(.down)
                        let tOld = tNow - TimeInterval(gap)
                        let convA = "sameA-\(label)"
                        let emptyB = "emptyB-\(label)"
                        let turnA = priorTurn ? PluginWorkflowTurn(nativeTurnID: "turn-\(label)", transcriptPath: "/tmp/\(label).jsonl") : nil
                        let priorRecap: SessionRecap? = staleRecap ? SessionRecap(tokensUsed: 150, summary: "earlier-\(label)") : nil

                        let aWorking = makePane(conversation: convA, state: .working, activity: tOld - 1)
                        liveHostPane.setValue(aWorking)
                        await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .working, conversationID: nil)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aWorking]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == convA
                                && store.session(for: "%1", hostId: pairID)?.state == .working
                        }

                        let beforeRead = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: "earlier-\(label)"),
                            completionTurn: turnA,
                            conversationID: nil
                        )
                        let aRead = makePane(conversation: convA, state: .idle, activity: tOld, turn: turnA, recap: priorRecap)
                        liveHostPane.setValue(aRead)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aRead]))
                        try await wait {
                            snapshotCount.value > beforeRead
                                && store.session(for: "%1", hostId: pairID)?.state == .idle
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == "earlier-\(label)"
                        }

                        let (gate, release) = AsyncStream<Void>.makeStream()
                        defer { release.finish() }
                        delayedEntered.setValue(false)
                        delayedGate.setValue(gate)
                        expectedRelayRequests += 1
                        let sent = await pair.viewer.requestSessionState()
                        #expect(sent)
                        try await wait { delayedEntered.value }

                        let beforeStatus = statusCount.value
                        let beforeDelayed = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: "answer-\(label)"),
                            conversationID: nil
                        )
                        try await wait {
                            statusCount.value > beforeStatus
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == "answer-\(label)"
                        }

                        release.finish()
                        try await wait { snapshotCount.value > beforeDelayed }
                        #expect(lastAnnotatedPaneIDs.value.contains("%1"))
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "answer-\(label)")

                        // Real post-read A `.idle` arrives un-annotated and confirms A.
                        let beforeRealA = snapshotCount.value
                        let aSecondRead = makePane(conversation: convA, state: .idle, activity: tNow, turn: nil, recap: priorRecap)
                        liveHostPane.setValue(aSecondRead)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aSecondRead]))
                        try await wait { snapshotCount.value > beforeRealA }
                        #expect(lastAnnotatedPaneIDs.value.isEmpty)
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "answer-\(label)")

                        // Silent switch to empty B immediately clears A's second summary.
                        let emptyPane = makePane(conversation: emptyB, state: .idle, activity: tNow)
                        liveHostPane.setValue(emptyPane)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": emptyPane]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == emptyB
                        }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                        #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    }

                    // Part 3 (P2-07 `jointLater` & `jointRecap` over live Relay): one shared
                    // pre-status A `.idle` (tOld) snapshot is delivered twice (first for Viewer's
                    // in-flight `requestSessionState()`, then as an un-annotated Host broadcast)
                    // after B completes at `tNow = tOld + 1`. B `.idle` (tNow) reclaims ownership
                    // and C clears it; `jointLaterA` confirms A and clears on empty B.
                    for (label, withPriorRecap) in [("jointLater", false), ("jointRecap", true)] {
                        try await waitForFreshSecondHeadroom()
                        let tNow = Date().timeIntervalSince1970.rounded(.down)
                        let tOld = tNow - 1
                        let oldID = "old-\(label)"
                        let newID = "new-\(label)"
                        let emptyID = "empty-\(label)"
                        let priorRecap: SessionRecap? = withPriorRecap ? SessionRecap(tokensUsed: 150, summary: "earlier-\(label)") : nil

                        let oldWorking = makePane(conversation: oldID, state: .working, activity: tOld - 1)
                        liveHostPane.setValue(oldWorking)
                        await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .working, conversationID: nil)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldWorking]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == oldID
                                && store.session(for: "%1", hostId: pairID)?.state == .working
                        }

                        let beforeRead = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: "earlier-\(label)"),
                            conversationID: nil
                        )
                        let oldRead = makePane(conversation: oldID, state: .idle, activity: tOld, recap: priorRecap)
                        liveHostPane.setValue(oldRead)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldRead]))
                        try await wait {
                            snapshotCount.value > beforeRead
                                && store.session(for: "%1", hostId: pairID)?.state == .idle
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == "earlier-\(label)"
                        }

                        let (gate, release) = AsyncStream<Void>.makeStream()
                        defer { release.finish() }
                        delayedEntered.setValue(false)
                        delayedGate.setValue(gate)
                        expectedRelayRequests += 1
                        let sent = await pair.viewer.requestSessionState()
                        #expect(sent)
                        try await wait { delayedEntered.value }

                        let beforeStatus = statusCount.value
                        let beforeFirstStale = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: "answer-\(label)"),
                            conversationID: nil
                        )
                        try await wait {
                            statusCount.value > beforeStatus
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == "answer-\(label)"
                        }

                        // First copy arrives annotated for Viewer's refresh, second arrives
                        // un-annotated from the overlapping Host broadcast of the same build.
                        release.finish()
                        try await wait { snapshotCount.value > beforeFirstStale }
                        #expect(lastAnnotatedPaneIDs.value.contains("%1"))

                        let beforeSecondStale = snapshotCount.value
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldRead]))
                        try await wait { snapshotCount.value > beforeSecondStale }
                        #expect(lastAnnotatedPaneIDs.value.isEmpty)

                        let newRead = makePane(conversation: newID, state: .idle, activity: tNow)
                        liveHostPane.setValue(newRead)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": newRead]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == newID
                        }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "answer-\(label)")
                        #expect(Array(store.paneStates.values).pendingSessionCount == 0)

                        let beforeRefresh = snapshotCount.value
                        expectedRelayRequests += 1
                        _ = await pair.viewer.requestSessionState()
                        try await wait { snapshotCount.value > beforeRefresh }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "answer-\(label)")

                        let emptyPane = makePane(conversation: emptyID, state: .idle, activity: tNow)
                        liveHostPane.setValue(emptyPane)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": emptyPane]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == emptyID
                        }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                        #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    }

                    // Part 4 (P2-09 `manual` & `manualRecap` over live Relay): A completes from
                    // `.working` while a Viewer refresh is in flight, then user sets manual
                    // `cliSessionState = .waiting` before A's post-read `.idle` ships. A still
                    // confirms ownership and silent switch to empty B clears A's reply.
                    for (label, withMatchingRecap) in [("manual", false), ("manualRecap", true)] {
                        try await waitForFreshSecondHeadroom()
                        let tNow = Date().timeIntervalSince1970.rounded(.down)
                        let tWork = tNow - 1
                        let convA = "A-\(label)"
                        let emptyB = "B-\(label)"
                        let answer = "answer-\(label)"
                        let recap: SessionRecap? = withMatchingRecap ? SessionRecap(tokensUsed: 150, summary: answer) : nil

                        let aWorking = makePane(conversation: convA, state: .working, activity: tWork)
                        liveHostPane.setValue(aWorking)
                        await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .working, conversationID: nil)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aWorking]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == convA
                                && store.session(for: "%1", hostId: pairID)?.state == .working
                        }

                        let (gate, release) = AsyncStream<Void>.makeStream()
                        defer { release.finish() }
                        delayedEntered.setValue(false)
                        delayedGate.setValue(gate)
                        expectedRelayRequests += 1
                        let sent = await pair.viewer.requestSessionState()
                        #expect(sent)
                        try await wait { delayedEntered.value }

                        let beforeStatus = statusCount.value
                        let beforeWorkingStale = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: answer),
                            conversationID: nil
                        )
                        try await wait {
                            statusCount.value > beforeStatus
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == answer
                        }

                        release.finish()
                        try await wait { snapshotCount.value > beforeWorkingStale }

                        let beforeManualRead = snapshotCount.value
                        let aManualRead = makePane(
                            conversation: convA,
                            state: .idle,
                            activity: tNow,
                            recap: recap,
                            cliSessionState: .waiting
                        )
                        liveHostPane.setValue(aManualRead)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aManualRead]))
                        try await wait {
                            snapshotCount.value > beforeManualRead
                                && store.session(for: "%1", hostId: pairID)?.state == .idle
                        }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == answer)

                        let emptyPane = makePane(conversation: emptyB, state: .idle, activity: tNow)
                        liveHostPane.setValue(emptyPane)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": emptyPane]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == emptyB
                        }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                        #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    }

                    // Part 5 (P2-07 `dualB` vs `dualA` with positive cumulative telemetry):
                    // two same-second stale A `.idle` snapshots carrying `tokensUsed = 150`
                    // and A's earlier recap stay rejected so B preserves its reply, while A
                    // rewriting its recap confirms A and clears on empty B.
                    for (label, sourceB) in [("dualB", true), ("dualA", false)] {
                        try await waitForFreshSecondHeadroom()
                        let tNow = Date().timeIntervalSince1970.rounded(.down)
                        let oldID = "old-\(label)"
                        let newID = "new-\(label)"
                        let emptyID = "empty-\(label)"
                        let telemetry = SessionTelemetry(tokensUsed: 150)
                        let earlier = "earlier-\(label)"
                        let answer = "answer-\(label)"
                        let earlierRecap = SessionRecap(telemetry: telemetry, projectName: nil, summary: earlier, isFinal: false)
                        let answerRecap = SessionRecap(telemetry: telemetry, projectName: nil, summary: answer, isFinal: false)

                        let oldWorking = makePane(conversation: oldID, state: .working, activity: tNow - 1)
                        liveHostPane.setValue(oldWorking)
                        await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .working, conversationID: nil)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldWorking]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == oldID
                                && store.session(for: "%1", hostId: pairID)?.state == .working
                        }

                        let beforeRead = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: earlier),
                            conversationID: nil
                        )
                        let oldRead = makePane(conversation: oldID, state: .idle, activity: tNow, recap: earlierRecap, telemetry: telemetry)
                        liveHostPane.setValue(oldRead)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldRead]))
                        try await wait {
                            snapshotCount.value > beforeRead
                                && store.session(for: "%1", hostId: pairID)?.state == .idle
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == earlier
                        }

                        let (gate, release) = AsyncStream<Void>.makeStream()
                        defer { release.finish() }
                        delayedEntered.setValue(false)
                        delayedGate.setValue(gate)
                        expectedRelayRequests += 1
                        let sent = await pair.viewer.requestSessionState()
                        #expect(sent)
                        try await wait { delayedEntered.value }

                        let beforeStatus = statusCount.value
                        let beforeFirstStale = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: answer),
                            conversationID: nil
                        )
                        try await wait {
                            statusCount.value > beforeStatus
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == answer
                        }

                        release.finish()
                        try await wait { snapshotCount.value > beforeFirstStale }
                        #expect(lastAnnotatedPaneIDs.value.contains("%1"))

                        let beforeSecondStale = snapshotCount.value
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldRead]))
                        try await wait { snapshotCount.value > beforeSecondStale }
                        #expect(lastAnnotatedPaneIDs.value.isEmpty)

                        if sourceB {
                            let newRead = makePane(conversation: newID, state: .idle, activity: tNow)
                            liveHostPane.setValue(newRead)
                            await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": newRead]))
                            try await wait {
                                store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == newID
                            }
                            #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == answer)
                            let emptyPane = makePane(conversation: emptyID, state: .idle, activity: tNow)
                            liveHostPane.setValue(emptyPane)
                            await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": emptyPane]))
                            try await wait {
                                store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == emptyID
                            }
                            #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                        } else {
                            let beforeRealA = snapshotCount.value
                            let aRewritten = makePane(conversation: oldID, state: .idle, activity: tNow, recap: answerRecap, telemetry: telemetry)
                            liveHostPane.setValue(aRewritten)
                            await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aRewritten]))
                            try await wait { snapshotCount.value > beforeRealA }
                            #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == answer)
                            let emptyPane = makePane(conversation: emptyID, state: .idle, activity: tNow)
                            liveHostPane.setValue(emptyPane)
                            await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": emptyPane]))
                            try await wait {
                                store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == emptyID
                            }
                            #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                        }
                    }

                    // Part 6 (P2-09 `idleSameOldTurn` over live Relay): A's turn-1 snapshot
                    // carried a native `completionTurn`; A completes again in the same second
                    // without a turn and user sets manual `.waiting` before A's post-read
                    // snapshot ships. Clearing the prior turn confirms A so empty B clears.
                    do {
                        try await waitForFreshSecondHeadroom()
                        let tNow = Date().timeIntervalSince1970.rounded(.down)
                        let convA = "A-idleSameOldTurn"
                        let emptyB = "B-idleSameOldTurn"
                        let priorTurn = PluginWorkflowTurn(nativeTurnID: "prior-relay-oldturn", transcriptPath: "/tmp/oldturn.jsonl")
                        let answer = "answer-idleSameOldTurn"

                        let aWorking = makePane(conversation: convA, state: .working, activity: tNow - 1)
                        liveHostPane.setValue(aWorking)
                        await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .working, conversationID: nil)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aWorking]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == convA
                                && store.session(for: "%1", hostId: pairID)?.state == .working
                        }

                        let beforeRead = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: "first-idleSameOldTurn"),
                            completionTurn: priorTurn,
                            conversationID: nil
                        )
                        let aRead = makePane(conversation: convA, state: .idle, activity: tNow, turn: priorTurn)
                        liveHostPane.setValue(aRead)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aRead]))
                        try await wait {
                            snapshotCount.value > beforeRead
                                && store.session(for: "%1", hostId: pairID)?.state == .idle
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == "first-idleSameOldTurn"
                        }

                        let (gate, release) = AsyncStream<Void>.makeStream()
                        defer { release.finish() }
                        delayedEntered.setValue(false)
                        delayedGate.setValue(gate)
                        expectedRelayRequests += 1
                        let sent = await pair.viewer.requestSessionState()
                        #expect(sent)
                        try await wait { delayedEntered.value }

                        let beforeStatus = statusCount.value
                        let beforeDelayed = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: answer),
                            conversationID: nil
                        )
                        try await wait {
                            statusCount.value > beforeStatus
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == answer
                        }

                        release.finish()
                        try await wait { snapshotCount.value > beforeDelayed }
                        #expect(lastAnnotatedPaneIDs.value.contains("%1"))

                        let beforeManualRead = snapshotCount.value
                        let aManualRead = makePane(conversation: convA, state: .idle, activity: tNow, turn: nil, cliSessionState: .waiting)
                        liveHostPane.setValue(aManualRead)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aManualRead]))
                        try await wait { snapshotCount.value > beforeManualRead }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == answer)

                        let emptyPane = makePane(conversation: emptyB, state: .idle, activity: tNow)
                        liveHostPane.setValue(emptyPane)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": emptyPane]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == emptyB
                        }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                        #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    }

                    // Part 7 (P2-07 `afterSingleB`, `afterB` vs `afterA` over live Relay):
                    // telemetry arrives after A's first turn (`tokensUsed = 150`, `recap == nil`).
                    // Delayed A `.idle` snapshot(s) lacking a matching recap cannot steal B's
                    // same-second reply, while A writing a matching recap confirms A and clears on B.
                    for (label, sourceB, withViewerRefresh) in [
                        ("afterSingleB", true, false),
                        ("afterB", true, true),
                        ("afterA", false, true),
                    ] {
                        try await waitForFreshSecondHeadroom()
                        let tNow = Date().timeIntervalSince1970.rounded(.down)
                        let oldID = "old-\(label)"
                        let newID = "new-\(label)"
                        let emptyID = "empty-\(label)"
                        let telemetry = SessionTelemetry(tokensUsed: 150)
                        let earlier = "earlier-\(label)"
                        let answer = "answer-\(label)"
                        let answerRecap = SessionRecap(telemetry: telemetry, projectName: nil, summary: answer, isFinal: false)

                        let oldWorking = makePane(conversation: oldID, state: .working, activity: tNow - 1)
                        liveHostPane.setValue(oldWorking)
                        await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .working, conversationID: nil)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldWorking]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == oldID
                                && store.session(for: "%1", hostId: pairID)?.state == .working
                        }

                        let beforeRead = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: earlier),
                            conversationID: nil
                        )
                        let oldReadNoUsage = makePane(conversation: oldID, state: .idle, activity: tNow)
                        liveHostPane.setValue(oldReadNoUsage)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldReadNoUsage]))
                        try await wait {
                            snapshotCount.value > beforeRead
                                && store.session(for: "%1", hostId: pairID)?.state == .idle
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == earlier
                        }

                        // Independent telemetry push updates `tokensUsed` to 150 with `recap == nil`.
                        let beforeUsage = snapshotCount.value
                        let oldWithUsage = makePane(conversation: oldID, state: .idle, activity: tNow, recap: nil, telemetry: telemetry)
                        liveHostPane.setValue(oldWithUsage)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldWithUsage]))
                        try await wait {
                            snapshotCount.value > beforeUsage
                                && store.paneState(for: "%1", hostId: pairID)?.telemetry?.tokensUsed == 150
                        }

                        if withViewerRefresh {
                            let (gate, release) = AsyncStream<Void>.makeStream()
                            defer { release.finish() }
                            delayedEntered.setValue(false)
                            delayedGate.setValue(gate)
                            expectedRelayRequests += 1
                            let sent = await pair.viewer.requestSessionState()
                            #expect(sent)
                            try await wait { delayedEntered.value }

                            let beforeStatus = statusCount.value
                            let beforeFirstStale = snapshotCount.value
                            await pair.host.sendAgentSessionStatus(
                                sessionId: "%1",
                                pluginId: "codex",
                                state: .doneWorking(summary: answer),
                                conversationID: nil
                            )
                            try await wait {
                                statusCount.value > beforeStatus
                                    && store.lastTurnSummary(for: "%1", hostId: pairID) == answer
                            }

                            release.finish()
                            try await wait { snapshotCount.value > beforeFirstStale }
                            #expect(lastAnnotatedPaneIDs.value.contains("%1"))
                        } else {
                            let beforeStatus = statusCount.value
                            await pair.host.sendAgentSessionStatus(
                                sessionId: "%1",
                                pluginId: "codex",
                                state: .doneWorking(summary: answer),
                                conversationID: nil
                            )
                            try await wait {
                                statusCount.value > beforeStatus
                                    && store.lastTurnSummary(for: "%1", hostId: pairID) == answer
                            }
                        }

                        // Un-annotated Host broadcast of the pre-status A `.idle` (150 tokens, nil recap).
                        let beforeBroadcast = snapshotCount.value
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldWithUsage]))
                        try await wait { snapshotCount.value > beforeBroadcast }
                        #expect(lastAnnotatedPaneIDs.value.isEmpty)

                        if sourceB {
                            let newRead = makePane(conversation: newID, state: .idle, activity: tNow)
                            liveHostPane.setValue(newRead)
                            await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": newRead]))
                            try await wait {
                                store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == newID
                            }
                            #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == answer)
                            let emptyPane = makePane(conversation: emptyID, state: .idle, activity: tNow)
                            liveHostPane.setValue(emptyPane)
                            await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": emptyPane]))
                            try await wait {
                                store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == emptyID
                            }
                            #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                        } else {
                            let beforeRealA = snapshotCount.value
                            let aWithRecap = makePane(conversation: oldID, state: .idle, activity: tNow, recap: answerRecap, telemetry: telemetry)
                            liveHostPane.setValue(aWithRecap)
                            await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aWithRecap]))
                            try await wait { snapshotCount.value > beforeRealA }
                            #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == answer)
                            let emptyPane = makePane(conversation: emptyID, state: .idle, activity: tNow)
                            liveHostPane.setValue(emptyPane)
                            await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": emptyPane]))
                            try await wait {
                                store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == emptyID
                            }
                            #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                        }
                    }

                    // Part 8 (P2-07 `singleB`, `sharedB` vs `singleA` & `postA` over live Relay):
                    // both turns reply "Done"; A's cumulative usage rises 100 -> 150 while its
                    // prior recap stays at 100. Delayed A `.idle` snapshots carrying that lagging
                    // recap stay rejected so B preserves "Done", while `singleA` (recap updates to
                    // 150) and `postA` (usage rises 100 -> 150 only after completion) confirm A
                    // and clear on empty B.
                    let relayTelemetry100 = SessionTelemetry(tokensUsed: 100)
                    let relayTelemetry150 = SessionTelemetry(tokensUsed: 150)
                    let relayRecap100 = SessionRecap(telemetry: relayTelemetry100, projectName: nil, summary: "Done", isFinal: false)
                    let relayRecap150 = SessionRecap(telemetry: relayTelemetry150, projectName: nil, summary: "Done", isFinal: false)
                    for (label, sourceB, withViewerRefresh) in [
                        ("sameSingleB", true, false),
                        ("sameSharedB", true, true),
                        ("sameSingleA", false, false),
                    ] {
                        try await waitForFreshSecondHeadroom()
                        let tNow = Date().timeIntervalSince1970.rounded(.down)
                        let oldID = "old-\(label)"
                        let newID = "new-\(label)"
                        let emptyID = "empty-\(label)"

                        let oldWorking = makePane(conversation: oldID, state: .working, activity: tNow - 1)
                        liveHostPane.setValue(oldWorking)
                        await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .working, conversationID: nil)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldWorking]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == oldID
                                && store.session(for: "%1", hostId: pairID)?.state == .working
                        }

                        let beforeRead = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(
                            sessionId: "%1",
                            pluginId: "codex",
                            state: .doneWorking(summary: "Done"),
                            conversationID: nil
                        )
                        let oldRead100 = makePane(conversation: oldID, state: .idle, activity: tNow, recap: relayRecap100, telemetry: relayTelemetry100)
                        liveHostPane.setValue(oldRead100)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldRead100]))
                        try await wait {
                            snapshotCount.value > beforeRead
                                && store.session(for: "%1", hostId: pairID)?.state == .idle
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == "Done"
                        }

                        let beforeUsage = snapshotCount.value
                        let oldWithUsage150 = makePane(conversation: oldID, state: .idle, activity: tNow, recap: relayRecap100, telemetry: relayTelemetry150)
                        liveHostPane.setValue(oldWithUsage150)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldWithUsage150]))
                        try await wait {
                            snapshotCount.value > beforeUsage
                                && store.paneState(for: "%1", hostId: pairID)?.telemetry?.tokensUsed == 150
                        }

                        if withViewerRefresh {
                            let (gate, release) = AsyncStream<Void>.makeStream()
                            defer { release.finish() }
                            delayedEntered.setValue(false)
                            delayedGate.setValue(gate)
                            expectedRelayRequests += 1
                            let sent = await pair.viewer.requestSessionState()
                            #expect(sent)
                            try await wait { delayedEntered.value }

                            let beforeStatus = statusCount.value
                            let beforeFirstStale = snapshotCount.value
                            await pair.host.sendAgentSessionStatus(
                                sessionId: "%1",
                                pluginId: "codex",
                                state: .doneWorking(summary: "Done"),
                                conversationID: nil
                            )
                            try await wait { statusCount.value > beforeStatus }

                            release.finish()
                            try await wait { snapshotCount.value > beforeFirstStale }
                            #expect(lastAnnotatedPaneIDs.value.contains("%1"))
                        } else {
                            let beforeStatus = statusCount.value
                            await pair.host.sendAgentSessionStatus(
                                sessionId: "%1",
                                pluginId: "codex",
                                state: .doneWorking(summary: "Done"),
                                conversationID: nil
                            )
                            try await wait { statusCount.value > beforeStatus }
                        }

                        let beforeBroadcast = snapshotCount.value
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": oldWithUsage150]))
                        try await wait { snapshotCount.value > beforeBroadcast }
                        #expect(lastAnnotatedPaneIDs.value.isEmpty)

                        if sourceB {
                            let newRead = makePane(conversation: newID, state: .idle, activity: tNow)
                            liveHostPane.setValue(newRead)
                            await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": newRead]))
                            try await wait {
                                store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == newID
                            }
                            #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "Done")
                            let emptyPane = makePane(conversation: emptyID, state: .idle, activity: tNow)
                            liveHostPane.setValue(emptyPane)
                            await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": emptyPane]))
                            try await wait {
                                store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == emptyID
                            }
                            #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                        } else {
                            let beforeRealA = snapshotCount.value
                            let aUpdated150 = makePane(conversation: oldID, state: .idle, activity: tNow, recap: relayRecap150, telemetry: relayTelemetry150)
                            liveHostPane.setValue(aUpdated150)
                            await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aUpdated150]))
                            try await wait { snapshotCount.value > beforeRealA }
                            #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "Done")
                            let emptyPane = makePane(conversation: emptyID, state: .idle, activity: tNow)
                            liveHostPane.setValue(emptyPane)
                            await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": emptyPane]))
                            try await wait {
                                store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == emptyID
                            }
                            #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                        }
                    }

                    // Control `postA`: usage rises from 100 -> 150 only after A's second "Done".
                    do {
                        try await waitForFreshSecondHeadroom()
                        let tNow = Date().timeIntervalSince1970.rounded(.down)
                        let convA = "A-samePostA"
                        let emptyB = "B-samePostA"

                        let aWorking = makePane(conversation: convA, state: .working, activity: tNow - 1)
                        liveHostPane.setValue(aWorking)
                        await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .working, conversationID: nil)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aWorking]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == convA
                                && store.session(for: "%1", hostId: pairID)?.state == .working
                        }

                        let beforeFirst = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .doneWorking(summary: "Done"), conversationID: nil)
                        let aRead100 = makePane(conversation: convA, state: .idle, activity: tNow, recap: relayRecap100, telemetry: relayTelemetry100)
                        liveHostPane.setValue(aRead100)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aRead100]))
                        try await wait { snapshotCount.value > beforeFirst }

                        let beforeStatus = statusCount.value
                        let beforeSecond = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .doneWorking(summary: "Done"), conversationID: nil)
                        try await wait { statusCount.value > beforeStatus }

                        let aPostUsage150 = makePane(conversation: convA, state: .idle, activity: tNow, recap: relayRecap100, telemetry: relayTelemetry150)
                        liveHostPane.setValue(aPostUsage150)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aPostUsage150]))
                        try await wait { snapshotCount.value > beforeSecond }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == "Done")

                        let emptyPane = makePane(conversation: emptyB, state: .idle, activity: tNow)
                        liveHostPane.setValue(emptyPane)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": emptyPane]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == emptyB
                        }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                    }

                    // Part 9 (P2-09 `OTLPTelemetryAccumulator` 255 vs 256 session eviction and
                    // post-stop usage climb back to >= prior 150 over live Relay): after 256
                    // distinct sessions evict A from the accumulator, A's newly stamped matching
                    // recap (100 < prior 150) must still confirm A even when follow-up Codex
                    // usage climbs to 149, 150, 151, or 160 before the first read snapshot (as
                    // well as the `readFirst` control), so silent switch to empty B clears.
                    for (label, otherSessions, expectedRecapTokens, postTokens, readFirst) in [
                        ("retained255", 255, 160, nil as Int?, false),
                        ("evicted256", 256, 100, nil, false),
                        ("evictedPost149", 256, 100, 149, false),
                        ("evictedPost150", 256, 100, 150, false),
                        ("evictedPost151", 256, 100, 151, false),
                        ("evictedPost160", 256, 100, 160, false),
                        ("evictedPost160Again", 256, 100, 160, false),
                        ("evictedReadFirst160", 256, 100, 160, true),
                    ] {
                        try await waitForFreshSecondHeadroom()
                        let tNow = Date().timeIntervalSince1970.rounded(.down)
                        let tWork = tNow - 1
                        let convA = "A-\(label)"
                        let emptyB = "B-\(label)"
                        let answer = "answer-\(label)"
                        var accumulator = OTLPTelemetryAccumulator()

                        func recordCodex(_ sid: String, input: Int, cached: Int = 0) throws -> SessionTelemetry {
                            let json = """
                            {"resourceLogs":[{"scopeLogs":[{"logRecords":[{"attributes":[
                            {"key":"event.name","value":{"stringValue":"codex.sse_event"}},
                            {"key":"event.kind","value":{"stringValue":"response.completed"}},
                            {"key":"conversation.id","value":{"stringValue":"\(sid)"}},
                            {"key":"input_token_count","value":{"intValue":"\(input)"}},
                            {"key":"output_token_count","value":{"intValue":"10"}},
                            {"key":"cached_token_count","value":{"intValue":"\(cached)"}},
                            {"key":"model","value":{"stringValue":"gpt-5-codex"}}
                            ]}]}]}]}
                            """
                            let request = try JSONDecoder().decode(OTLPLogsRequest.self, from: Data(json.utf8))
                            return try #require(accumulator.ingestLogs(request).telemetryUpdates[sid])
                        }

                        let firstTelemetry = try recordCodex(convA, input: 140)
                        #expect(firstTelemetry.tokensUsed == 150)
                        let firstRecap = SessionRecap(telemetry: firstTelemetry, projectName: nil, summary: "first-\(label)", isFinal: false)

                        let aWorking1 = makePane(conversation: convA, state: .working, activity: tWork - 1)
                        liveHostPane.setValue(aWorking1)
                        await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .working, conversationID: nil)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aWorking1]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == convA
                                && store.session(for: "%1", hostId: pairID)?.state == .working
                        }

                        let beforeFirstRead = snapshotCount.value
                        await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .doneWorking(summary: "first-\(label)"), conversationID: nil)
                        let aRead1 = makePane(conversation: convA, state: .idle, activity: tWork, recap: firstRecap, telemetry: firstTelemetry)
                        liveHostPane.setValue(aRead1)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aRead1]))
                        try await wait {
                            snapshotCount.value > beforeFirstRead
                                && store.lastTurnSummary(for: "%1", hostId: pairID) == "first-\(label)"
                        }

                        for index in 0..<otherSessions {
                            _ = try recordCodex("other-\(label)-\(index)", input: 100)
                        }
                        #expect((accumulator.telemetry(for: convA) != nil) == (otherSessions == 255))

                        let beforeWork2 = snapshotCount.value
                        let aWorking2 = makePane(conversation: convA, state: .working, activity: tWork, recap: nil, telemetry: firstTelemetry)
                        liveHostPane.setValue(aWorking2)
                        await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .working, conversationID: nil)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aWorking2]))
                        try await wait {
                            snapshotCount.value > beforeWork2
                                && store.session(for: "%1", hostId: pairID)?.state == .working
                        }

                        let secondTelemetry = try recordCodex(convA, input: 180, cached: 90)
                        #expect(secondTelemetry.tokensUsed == expectedRecapTokens)
                        let secondRecap = SessionRecap(telemetry: secondTelemetry, projectName: nil, summary: answer, isFinal: false)

                        let beforeStatus = statusCount.value
                        await pair.host.sendAgentSessionStatus(sessionId: "%1", pluginId: "codex", state: .doneWorking(summary: answer), conversationID: nil)
                        try await wait { statusCount.value > beforeStatus }

                        var snapshotTelemetry = secondTelemetry
                        if let postTokens, !readFirst {
                            snapshotTelemetry = try recordCodex(convA, input: postTokens + 70, cached: 90)
                            #expect(snapshotTelemetry.tokensUsed == postTokens)
                        }

                        let beforeRead2 = snapshotCount.value
                        let aRead2 = makePane(conversation: convA, state: .idle, activity: tNow, recap: secondRecap, telemetry: snapshotTelemetry)
                        liveHostPane.setValue(aRead2)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": aRead2]))
                        try await wait { snapshotCount.value > beforeRead2 }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == answer)

                        if let postTokens, readFirst {
                            let postTelemetry = try recordCodex(convA, input: postTokens + 70, cached: 90)
                            #expect(postTelemetry.tokensUsed == postTokens)
                            let aRead2Post = makePane(conversation: convA, state: .idle, activity: tNow, recap: secondRecap, telemetry: postTelemetry)
                            liveHostPane.setValue(aRead2Post)
                        }

                        let beforeRefreshA = snapshotCount.value
                        expectedRelayRequests += 1
                        _ = await pair.viewer.requestSessionState()
                        try await wait { snapshotCount.value > beforeRefreshA }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == answer)

                        let emptyPane = makePane(conversation: emptyB, state: .idle, activity: tNow)
                        liveHostPane.setValue(emptyPane)
                        await pair.host.pushSessionState(SessionStateMessage(pairId: pairID, paneStates: ["%1": emptyPane]))
                        try await wait {
                            store.paneState(for: "%1", hostId: pairID)?.claudeSessionID == emptyB
                        }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                        #expect(Array(store.paneStates.values).pendingSessionCount == 0)

                        let beforeRefreshB = snapshotCount.value
                        expectedRelayRequests += 1
                        _ = await pair.viewer.requestSessionState()
                        try await wait { snapshotCount.value > beforeRefreshB }
                        #expect(store.lastTurnSummary(for: "%1", hostId: pairID) == nil)
                        #expect(Array(store.paneStates.values).pendingSessionCount == 0)
                    }

                    #expect((relay.stateRequests[pairID] ?? 0) == expectedRelayRequests)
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

            @Test(arguments: [false, true])
            func versionMismatchCancelsHandshakeRecovery(host: Bool) async throws {
                try await withRelay { relay in
                    relay.failures["version"] = .hello
                    let pair = try await relay.connectPair("version")
                    try await wait { relay.discarded > 0 }
                    try await relay.send(.peerHello(.init(appVersion: "1.0", minRequiredPartnerVersion: "1.0")), pair: "version", to: host ? .host : .viewer)
                    try await wait { host ? pair.host.versionMismatch != nil : pair.viewer.versionMismatch != nil }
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
