import CryptoKit
import CtrlxNetworking
import Dependencies
import DependenciesTestSupport
import Foundation
import Testing
import Vapor
@testable import CtrlxCommon
@testable import CtrlxEncryption

/// Regression coverage for the client half of issue #642: a network switch leaves
/// the viewer's WebSocket **half-open** (dead TCP, no `receive()` error), so the
/// client sat in `.connected` (green dot) forever while nothing flowed.
///
/// The fix is a pong-timeout watchdog in `pingLoop`: each keep-alive ping sets an
/// `awaitingPong` flag that any inbound frame clears. Two consecutive silent
/// rounds confirm the socket is half-open before the normal reconnection path runs.
///
/// This test models a half-open socket with a **mute** relay — it accepts the
/// WebSocket upgrade and then sends nothing (no pong, no data), which is exactly
/// how a half-open socket looks to the client. A live watchdog must notice the
/// dead cycle and reconnect; the mute server counts the reconnection as a second
/// upgrade. Without the watchdog the client stays connected forever and only ever
/// opens one socket.
///
/// `ViewerRelayClient` is `@MainActor`, so the test is too. Intervals are injected
/// (1s/1s) so the watchdog fires in seconds rather than the production 20s/10s.
@Suite(
    "ViewerRelayClient liveness watchdog (#642)",
    .dependency(SecretsService.inMemory()),
    .dependency(RelayCredentials.inMemory())
)
@MainActor
struct ViewerRelayClientLivenessTests {
    @Test("Same-type Context Fork never reaches a Host without the explicit capability")
    func sameAgentContextForkCapability() async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }
        let e2ee = try await E2EEService()
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let connection = ViewerConnection(pairedDevice: .init(id: "context-pair", hostName: "Host", username: "test", partnerPublicKey: key.base64EncodedString(), partnerPublicKeyId: "host-key"), e2eeService: e2ee)
        let client = connection.relayClient
        try await connection.connect(serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")), deviceId: "context-viewer", deviceName: "Viewer", publicKey: e2ee.publicKey.base64EncodedString(), publicKeyId: e2ee.keyId)
        defer { Task { await connection.disconnect() } }
        try #require(await waitUntil { upgrades.value == 1 && client.state.isConnected })
        try await upgrades.send(.peerHello(.init(appVersion: "3.1.29", minRequiredPartnerVersion: "")))
        try await upgrades.send(.sessionState(.init(pairId: connection.id, paneStates: [:], supportsAgentHandoff: true)))
        try #require(await waitUntil { client.isHostConnected && client.hostSupportsAgentHandoff })
        let source = try #require(AgentForkSource(pane: .init(paneId: "%1", sessionName: "work", currentPath: "/repo", agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: UUID().uuidString)))
        let request = ForkAgentSession(source: source, targetPluginID: "codex", useContextFork: true)
        let before = upgrades.inboundFrames
        if
            case let .failure(error as ViewerRelayClientError) = await client.sendCommand(request, paneId: "", timeout: 0.2),
            case let .commandFailed(message) = error {
            #expect(message.contains("Context Fork"))
        } else {
            Issue.record("Context Fork must be refused before transmission to an older Host")
        }
        #expect(upgrades.inboundFrames == before)
        try await upgrades.send(.sessionState(.init(pairId: connection.id, paneStates: [:], supportsAgentHandoff: true, supportsSameAgentContextFork: true)))
        try #require(await waitUntil { client.hostSupportsSameAgentContextFork })
        try await upgrades.send(.sessionState(.init(pairId: connection.id, paneStates: [:], supportsAgentHandoff: true)))
        try #require(await waitUntil { !client.hostSupportsSameAgentContextFork })
        try await upgrades.send(.sessionState(.init(pairId: connection.id, paneStates: [:], supportsSameAgentContextFork: true)))
        try #require(await waitUntil { client.hostSupportsSameAgentContextFork })
        try await upgrades.send(.hostDisconnected)
        try #require(await waitUntil { !client.isHostConnected })
        #expect(!client.hostSupportsSameAgentContextFork)
    }

    @Test("Workflow capabilities remain unknown until the current Host snapshot arrives")
    func workflowCapabilityReadiness() async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }
        let e2ee = try await E2EEService()
        let client = ViewerRelayClient()
        try await client.connect(serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")), pairId: "workflow-pair", deviceId: "workflow-viewer", deviceName: "Viewer", publicKey: e2ee.publicKey.base64EncodedString(), publicKeyId: e2ee.keyId, e2eeService: e2ee)
        defer { Task { await client.disconnect() } }
        try #require(await waitUntil { upgrades.value == 1 && client.state.isConnected })
        #expect(!client.hasReceivedSessionState)
        try await upgrades.send(.peerHello(.init(appVersion: "3.1.29", minRequiredPartnerVersion: "")))
        try #require(await waitUntil { client.isHostConnected })
        #expect(!client.hasReceivedSessionState && client.hostAgentWorkflowVersion == nil)
        try await upgrades.send(.sessionState(.init(pairId: "workflow-pair", paneStates: [:])))
        try #require(await waitUntil { client.hasReceivedSessionState })
        #expect(client.hostAgentWorkflowVersion == nil, "A received snapshot can confirm a genuinely old Host")
        #expect(client.diagnosticSessionState?.pairId == "workflow-pair" && client.diagnosticSessionStateAt != nil)
        let diagnosticDate = client.diagnosticSessionStateAt
        try await upgrades.send(.hostDisconnected)
        try #require(await waitUntil { !client.isHostConnected })
        #expect(!client.hasReceivedSessionState)
        #expect(client.diagnosticSessionState?.pairId == "workflow-pair" && client.diagnosticSessionStateAt == diagnosticDate, "Offline diagnostics retain the old snapshot while freshness is false")
        try await upgrades.send(.peerHello(.init(appVersion: "3.1.29", minRequiredPartnerVersion: "")))
        try #require(await waitUntil { client.isHostConnected })
        #expect(!client.hasReceivedSessionState)
        try await upgrades.send(.sessionState(.init(pairId: "workflow-pair", paneStates: [:], agentWorkflowVersion: AgentWorkflowWire.version)))
        try #require(await waitUntil { client.hasReceivedSessionState })
        #expect(client.hostAgentWorkflowVersion == AgentWorkflowWire.version)
        #expect(client.diagnosticSessionState?.agentWorkflowVersion == AgentWorkflowWire.version)
    }

    @Test("Room notes are gated on Host capability and reset on disconnect")
    func roomNotesCapability() async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }
        let e2ee = try await E2EEService()
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let connection = ViewerConnection(pairedDevice: .init(id: "notes-pair", hostName: "Host", username: "test", partnerPublicKey: key.base64EncodedString(), partnerPublicKeyId: "host-key"), e2eeService: e2ee)
        let client = connection.relayClient
        try await connection.connect(serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")), deviceId: "notes-viewer", deviceName: "Viewer", publicKey: e2ee.publicKey.base64EncodedString(), publicKeyId: e2ee.keyId)
        defer { Task { await connection.disconnect() } }
        try #require(await waitUntil { upgrades.value == 1 && client.state.isConnected })
        try await upgrades.send(.peerHello(.init(appVersion: "3.0.127", minRequiredPartnerVersion: "")))
        try await upgrades.send(.sessionState(.init(pairId: connection.id, paneStates: [:])))
        try #require(await waitUntil { client.isHostConnected })
        try #require(await waitUntil { upgrades.inboundFrames >= 2 })
        let before = upgrades.inboundFrames
        let request = ManageRoomNotes(roomID: UUID(), operation: .list)
        if
            case let .failure(error as ViewerRelayClientError) = await client.sendCommand(request, paneId: "", timeout: 0.2),
            case let .commandFailed(message) = error {
            #expect(message.contains("Update the Host"))
        } else {
            Issue.record("Notes must not reach an older Host")
        }
        #expect(upgrades.inboundFrames == before)
        let revision = UUID()
        try await upgrades.send(.sessionState(.init(pairId: connection.id, paneStates: [:], roomNotesRevision: revision, supportsRoomNoteCompletion: true)))
        try #require(await waitUntil { client.hostSupportsRoomNotes })
        #expect(client.roomNotesAccess(roomID: request.roomID).revision() == revision)
        #expect(!client.hostSupportsRoomNoteStatus)
        #expect(!client.hostSupportsRoomNoteDates && !client.roomNotesAccess(roomID: request.roomID).supportsDates())
        let reminderRequest = ManageRoomNotes(roomID: request.roomID, operation: .setReminderDate(id: UUID(), date: RoomNoteDate(year: 2_026, month: 12, day: 12), expectedDate: nil))
        let beforeReminder = upgrades.inboundFrames
        if case .failure(ViewerRelayClientError.commandFailed) = await client.sendCommand(reminderRequest, paneId: "", timeout: 0.2) { }
        else {
            Issue.record("Reminder writes must not reach an old Host")
        }
        #expect(upgrades.inboundFrames == beforeReminder)
        let statusRequest = ManageRoomNotes(roomID: request.roomID, operation: .setStatus(id: UUID(), status: .pendingAcceptance))
        let beforeStatus = upgrades.inboundFrames
        if case .failure(ViewerRelayClientError.commandFailed) = await client.sendCommand(statusRequest, paneId: "", timeout: 0.2) { }
        else {
            Issue.record("New status writes must not reach an old Host")
        }
        #expect(upgrades.inboundFrames == beforeStatus)
        let syncRequest = ManageRoomNotes(roomID: request.roomID, operation: .synchronize(knownContentIDs: [:]))
        #expect(!client.hostSupportsRoomNoteSync)
        if case .failure(ViewerRelayClientError.commandFailed) = await client.sendCommand(syncRequest, paneId: "", timeout: 0.2) { }
        else {
            Issue.record("Incremental reads must not reach an old Host")
        }
        #expect(upgrades.inboundFrames == beforeStatus)
        #expect(!client.hostSupportsRoomNoteCatalog)
        let catalogRequest = ManageRoomNotes(roomID: request.roomID, operation: .catalog(offset: 0, revision: nil))
        if case .failure(ViewerRelayClientError.commandFailed) = await client.sendCommand(catalogRequest, paneId: "", timeout: 0.2) { }
        else {
            Issue.record("Lazy reads must not reach an old Host")
        }
        #expect(upgrades.inboundFrames == beforeStatus)
        try await upgrades.send(.sessionState(.init(pairId: connection.id, paneStates: [:], roomNotesRevision: revision, supportsRoomNoteCompletion: true, supportsRoomNoteStatus: true, supportsRoomNoteDates: true)))
        try #require(await waitUntil { client.hostSupportsRoomNoteStatus })
        #expect(client.hostSupportsRoomNoteDates && client.roomNotesAccess(roomID: request.roomID).supportsDates())
        if case .failure(ViewerRelayClientError.timeout) = await client.sendCommand(reminderRequest, paneId: "", timeout: 0.2) { }
        else {
            Issue.record("Capable Hosts should receive reminder writes")
        }
        if case .failure(ViewerRelayClientError.timeout) = await client.sendCommand(statusRequest, paneId: "", timeout: 0.2) { }
        else {
            Issue.record("Capable Hosts should receive status commands")
        }
        if case .failure(ViewerRelayClientError.timeout) = await client.sendCommand(request, paneId: "", timeout: 0.2) { }
        else {
            Issue.record("Capable Host should receive notes commands")
        }
        #expect(await waitUntil { upgrades.inboundFrames > before })
        try await upgrades.send(.sessionState(.init(pairId: connection.id, paneStates: [:], roomNotesRevision: revision, supportsRoomNoteSync: true, supportsRoomNoteCatalog: true)))
        try #require(await waitUntil { client.hostSupportsRoomNoteSync && client.hostSupportsRoomNoteCatalog })
        if case .failure(ViewerRelayClientError.timeout) = await client.sendCommand(syncRequest, paneId: "", timeout: 0.2) { }
        else {
            Issue.record("Capable Hosts should receive incremental reads")
        }
        if case .failure(ViewerRelayClientError.timeout) = await client.sendCommand(catalogRequest, paneId: "", timeout: 0.2) { }
        else {
            Issue.record("Capable Hosts should receive lazy reads")
        }
        let cacheEpoch = client.roomNotesCache.epoch
        try await upgrades.send(.hostDisconnected)
        try #require(await waitUntil { !client.isHostConnected })
        #expect(!client.hostSupportsRoomNotes)
        #expect(!client.hostSupportsRoomNoteDates)
        #expect(!client.hostSupportsRoomNoteStatus)
        #expect(!client.hostSupportsRoomNoteSync)
        #expect(!client.hostSupportsRoomNoteCatalog && client.roomNotesCache.epoch != cacheEpoch)
    }

    @Test("Conditional chat reads never downgrade to legacy acknowledgements")
    func conditionalReadsRequireHostCapability() async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }
        let e2ee = try await E2EEService()
        let hostKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let connection = ViewerConnection(pairedDevice: .init(id: "read-pair", hostName: "Host", username: "test", partnerPublicKey: hostKey.base64EncodedString(), partnerPublicKeyId: "host-key"), e2eeService: e2ee)
        let client = connection.relayClient
        try await connection.connect(serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")), deviceId: "viewer", deviceName: "Viewer", publicKey: e2ee.publicKey.base64EncodedString(), publicKeyId: e2ee.keyId)
        defer { Task { await connection.disconnect() } }
        try #require(await waitUntil { upgrades.value == 1 && client.state.isConnected })
        let instance = AgentReplyReadTests.instance()
        var pane = AgentReplyReadTests.pane(instance)
        pane.tmuxWindowId = "@1"
        let store = RoomStore()
        let command = MarkHandled(expectedInstance: instance, expectedCompletion: pane.agentSession?.completionTurn)
        let hello = WebSocketMessage.peerHello(.init(appVersion: "3.0.127", minRequiredPartnerVersion: ""))
        try await upgrades.send(hello)
        for support in [nil, false, true, nil] as [Bool?] {
            let state = SessionStateMessage(pairId: connection.id, paneStates: [pane.paneId: pane], workspaceIdentity: .init(hostID: instance.hostID, serverID: instance.workspacePane.serverID), supportsWorkspaceInputIdentity: true, supportsConditionalMarkHandled: support)
            store.handleStateUpdate(state)
            try await upgrades.send(.sessionState(state))
            try #require(await waitUntil {
                client.isHostConnected && client.workspaceInputState.supportsConditionalMarkHandled == (support == true)
                    && client.workspaceInputState.binding(paneID: pane.paneId) != .unavailable
            })
            #expect((store.chatReplyReadBinding(instance: instance, connection: connection) != nil) == (support == true))
            store.acknowledgeChatReply(command, connection: connection)
            #expect(store.session(for: pane.paneId, hostId: connection.id)?.state == (support == true ? .idle : pane.agentSession?.state))
            let framesBeforeRead = upgrades.inboundFrames
            let result = await client.sendCommand(command, paneId: pane.paneId, timeout: 0.2)
            if support == true {
                if case .failure(ViewerRelayClientError.timeout) = result { } else {
                    Issue.record("A capable Host should receive the conditional read")
                }
                #expect(await waitUntil { upgrades.inboundFrames > framesBeforeRead })
            } else if
                case let .failure(error as ViewerRelayClientError) = result,
                case let .commandFailed(message) = error {
                #expect(message.contains("Update the Host Mac"))
            } else {
                Issue.record("A conditional read reached a Host without capability support")
            }
        }
        let beforeLegacyRead = upgrades.inboundFrames
        if case .failure(ViewerRelayClientError.timeout) = await client.sendCommand(MarkHandled(), paneId: pane.paneId, timeout: 0.2) { } else {
            Issue.record("The Agent terminal legacy read should still reach an older Host")
        }
        #expect(await waitUntil { upgrades.inboundFrames > beforeLegacyRead })
        try await upgrades.send(.sessionState(.init(pairId: connection.id, paneStates: [:], supportsConditionalMarkHandled: true)))
        try #require(await waitUntil { client.workspaceInputState.supportsConditionalMarkHandled })
        let epoch = client.hostConnectionEpoch
        try await upgrades.send(.hostDisconnected)
        try #require(await waitUntil { !client.isHostConnected })
        #expect(!client.workspaceInputState.supportsConditionalMarkHandled)
        try await upgrades.send(hello)
        try await upgrades.send(.sessionState(.init(pairId: connection.id, paneStates: [pane.paneId: pane])))
        try #require(await waitUntil { client.isHostConnected })
        #expect(client.hostConnectionEpoch != epoch)
        #expect(store.chatReplyReadBinding(instance: instance, connection: connection) == nil)
        #expect(!client.workspaceInputState.supportsConditionalMarkHandled)
        if case .failure = await client.sendCommand(command, paneId: pane.paneId, expectedHostConnectionEpoch: epoch) { } else {
            Issue.record("A pre-reconnect read must not reach the replacement Host")
        }
    }

    @Test("A half-open (mute) socket is detected and the client reconnects")
    func muteSocketTriggersReconnect() async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }

        // E2EE is required by `connect` but inert here: with no partner key it
        // establishes no session, and the mute server never sends anything to
        // decrypt. In-memory secrets keep the real Keychain untouched.
        let e2eeService = try await E2EEService()

        // 1s/1s intervals: two silent rounds confirm the mute socket ~4s in,
        // then the backoff reconnect (~1s) opens the second socket.
        let client = ViewerRelayClient(pingIntervalSeconds: 1, pongTimeoutSeconds: 1)

        try await client.connect(
            serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")),
            pairId: "test-pair",
            deviceId: "viewer-device",
            deviceName: "Test Viewer",
            publicKey: "dGVzdC1wdWJsaWMta2V5LTAxMjM0NTY3ODkwMTIzNDU2Nw==",
            publicKeyId: "viewer-key-id",
            e2eeService: e2eeService,
            partnerPublicKey: nil,
            partnerPublicKeyId: nil
        )
        defer { Task { await client.disconnect() } }

        // The client reports connected immediately after the upgrade — that's the
        // "green dot" that used to persist forever on a half-open socket.
        #expect(await waitUntil { client.state.isConnected })
        #expect(await waitUntil { upgrades.value >= 1 })

        // The crux: a second upgrade means the watchdog detected the mute socket
        // and drove a reconnect. Without the fix this never happens.
        let reconnected = await waitUntil(timeout: .seconds(10)) { upgrades.value >= 2 }
        #expect(
            reconnected,
            "Half-open socket was never detected — the client never reconnected (only one upgrade seen)"
        )
    }

    @Test("Foreground recovery refreshes Host presence without replacing a live Relay socket")
    func foregroundRecoveryRefreshesMissingHostPresence() async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }

        let e2eeService = try await E2EEService()

        let client = ViewerRelayClient(pingIntervalSeconds: 60, pongTimeoutSeconds: 10)
        try await client.connect(
            serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")),
            pairId: "presence-pair",
            deviceId: "viewer-device",
            deviceName: "Test Viewer",
            publicKey: "dGVzdC1wdWJsaWMta2V5LTAxMjM0NTY3ODkwMTIzNDU2Nw==",
            publicKeyId: "viewer-key-id",
            e2eeService: e2eeService,
            partnerPublicKey: nil,
            partnerPublicKeyId: nil
        )
        defer { Task { await client.disconnect() } }

        #expect(await waitUntil { client.state.isConnected })
        #expect(await waitUntil(timeout: .seconds(2)) { upgrades.inboundFrames >= 2 })
        #expect(!client.isHostConnected)

        let framesBeforeRecovery = upgrades.inboundFrames
        await client.reconnectImmediately()

        #expect(await waitUntil { upgrades.inboundFrames == framesBeforeRecovery + 1 })
        #expect(upgrades.value == 1, "Presence refresh replaced a healthy Relay socket")
    }

    @Test("A legacy rename cannot cross an observed window disappearance or Host reconnection", arguments: [false, true])
    func legacyRenameRejectsReplacement(reconnect: Bool) async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }
        let e2ee = try await E2EEService()
        let client = ViewerRelayClient(pingIntervalSeconds: 60, pongTimeoutSeconds: 10)
        let pairID = "legacy-pair"
        try await client.connect(
            serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")),
            pairId: pairID, deviceId: "viewer", deviceName: "Viewer",
            publicKey: e2ee.publicKey.base64EncodedString(), publicKeyId: e2ee.keyId,
            e2eeService: e2ee, partnerPublicKey: nil, partnerPublicKeyId: nil
        )
        defer { Task { await client.disconnect() } }
        try #require(await waitUntil { upgrades.value == 1 && client.state.isConnected })

        let pane = PaneState(paneId: "%1", sessionName: "work", windowIndex: 1)
        let hello = WebSocketMessage.peerHello(.init(appVersion: "3.0.127", minRequiredPartnerVersion: ""))
        let state = WebSocketMessage.sessionState(.init(pairId: pairID, paneStates: [pane.paneId: pane]))
        try await upgrades.send(hello)
        try await upgrades.send(state)
        try #require(await waitUntil {
            guard case .legacyWindow = client.workspaceInputState.windowBinding(target: pane.windowId) else { return false }
            return client.isHostConnected
        })
        let expectedBinding = client.workspaceInputState.windowBinding(target: pane.windowId)
        let originalEpoch = client.hostConnectionEpoch

        if reconnect {
            try await upgrades.send(.hostDisconnected)
            try #require(await waitUntil { !client.isHostConnected })
            try await upgrades.send(hello)
        } else {
            try await upgrades.send(.sessionState(.init(pairId: pairID, paneStates: [:])))
            try #require(await waitUntil {
                client.workspaceInputState.windowBinding(target: pane.windowId) == .legacy(pairID: pairID)
            })
        }
        try await upgrades.send(state)
        try #require(await waitUntil {
            guard case .legacyWindow = client.workspaceInputState.windowBinding(target: pane.windowId) else { return false }
            return client.isHostConnected
        })
        #expect(upgrades.value == 1)
        #expect((client.hostConnectionEpoch != originalEpoch) == reconnect)
        #expect(client.workspaceInputState.windowBinding(target: pane.windowId) != expectedBinding)
        let result = await client.sendCommand(
            SetWindowName(windowId: pane.windowId, name: "Stale name"), paneId: "",
            inputBinding: expectedBinding, expectedHostConnectionEpoch: originalEpoch
        )
        guard case let .failure(error as ViewerRelayClientError) = result else {
            Issue.record("The expired window binding should be rejected before sending the rename")
            return
        }
        switch (reconnect, error) {
        case (true, .notConnected):
            break
        case let (false, .commandFailed(message)):
            #expect(message.contains("terminal changed"))
        default:
            Issue.record("Unexpected rename result: \(error)")
        }
    }

    // MARK: - Polling

    @Test("Quota recovery interrupts the old stream and restores Host presence on the same open client")
    func quotaRecoveryRestoresHostPresence() async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }
        let e2ee = try await E2EEService()
        let client = ViewerRelayClient(pingIntervalSeconds: 60, pongTimeoutSeconds: 10)
        var interruptions = 0
        var hostDisconnects = 0
        client.onTransportInterrupted = { interruptions += 1 }
        client.onHostDisconnected = { hostDisconnects += 1 }
        try await client.connect(
            serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")),
            pairId: "quota-pair", deviceId: "viewer", deviceName: "Viewer",
            publicKey: e2ee.publicKey.base64EncodedString(), publicKeyId: e2ee.keyId,
            e2eeService: e2ee, partnerPublicKey: nil, partnerPublicKeyId: nil
        )
        defer { Task { await client.disconnect() } }
        try #require(await waitUntil { upgrades.value == 1 && client.state.isConnected })
        let hello = WebSocketMessage.peerHello(.init(appVersion: "3.0.127", minRequiredPartnerVersion: ""))
        try await upgrades.send(hello)
        try #require(await waitUntil { client.isHostConnected })
        let quota = RelayQuotaStatus(accountID: "account", accountName: "test", enabled: true, period: "2026-11", resetsAt: .distantFuture, baseBytes: 100, extraBytes: 0, usedBytes: 100, revision: 1)
        let failure = RelayAccessFailure(code: .quotaExceeded, message: "Add quota", quota: quota)
        try await upgrades.send(.error(.init(code: failure.code.rawValue, message: failure.message, recoverable: false, relayAccess: failure)))
        try #require(await waitUntil { client.relayAccessRestriction != nil })
        #expect(!client.isHostConnected)
        #expect(client.connectedHostName == nil)
        #expect(client.state == .error(failure.message))
        #expect(interruptions == 1)
        #expect(hostDisconnects == 0)

        let toppedUp = RelayQuotaStatus(accountID: "account", accountName: "test", enabled: true, period: quota.period, resetsAt: quota.resetsAt, baseBytes: 100, extraBytes: 100, usedBytes: 100, revision: 2)
        await withDependencies {
            $0[RelayAccessClient.self].status = { _, _, _ in RelayAccessStatus(metered: true, quota: toppedUp) }
        } operation: {
            await client.reconnectImmediately()
        }
        try #require(await waitUntil { upgrades.value == 2 && client.state.isConnected })
        try await upgrades.send(hello)
        #expect(await waitUntil { client.isHostConnected })
        #expect(client.relayAccessRestriction == nil)
        #expect(interruptions == 1)
    }

    private func waitUntil(
        timeout: Duration = .seconds(4),
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return await condition()
    }
}

// MARK: - Mute relay

/// A minimal Vapor server that accepts the relay's `/api/ws` upgrade and then
/// stays silent — the client's constructed URL is `<serverURL>/api/ws`, so the
/// route path must match. Each successful upgrade bumps the counter.
private struct MuteRelay {
    let app: Application
    let port: Int

    static func start(countingUpgradesInto counter: UpgradeCounter) async throws -> MuteRelay {
        let app = try await Application.make(.testing)
        app.webSocket("api", "ws") { _, ws in
            counter.increment(socket: ws)
            // Deliberately never send a pong or any frame: model a half-open socket.
            // Swallow inbound frames so nothing echoes back to clear `awaitingPong`.
            ws.onText { _, _ in counter.incrementInboundFrames() }
            ws.onBinary { _, _ in counter.incrementInboundFrames() }
        }
        do {
            try await app.asyncBoot()
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            guard let port = app.http.server.shared.localAddress?.port else {
                await app.server.shutdown()
                try await app.asyncShutdown()
                throw MuteRelayError.noPort
            }
            return MuteRelay(app: app, port: port)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    func stop() {
        let app = app
        Task {
            await app.server.shutdown()
            try? await app.asyncShutdown()
        }
    }
}

private enum MuteRelayError: Error {
    case noPort
}

/// Thread-safe counter of successful WebSocket upgrades (the route closure runs
/// on a NIO event loop).
final private class UpgradeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var frameCount = 0
    private var socket: WebSocket?

    func increment(socket: WebSocket) {
        lock.lock()
        count += 1
        self.socket = socket
        lock.unlock()
    }

    func send(_ message: WebSocketMessage) async throws {
        let socket = lock.withLock { self.socket }
        let connection = try #require(socket)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try await connection.send(raw: encoder.encode(message), opcode: .text)
    }

    func incrementInboundFrames() {
        lock.lock()
        frameCount += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    var inboundFrames: Int {
        lock.lock()
        defer { lock.unlock() }
        return frameCount
    }
}
