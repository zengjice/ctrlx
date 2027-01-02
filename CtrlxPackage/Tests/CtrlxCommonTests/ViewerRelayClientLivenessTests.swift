import CryptoKit
import CtrlxLoopbackTestSupport
import CtrlxNetworking
import Darwin
import Dependencies
import DependenciesTestSupport
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore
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
        try await upgrades.send(.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: "")))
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

        // D04: Fork model customization is refused before transmission to an older Host.
        let customModelFork = ForkAgentSession(
            source: source,
            targetProviderID: "openai:c2",
            modelPolicy: .custom,
            modelSelection: .init(model: "gpt-5.4", effort: "high")
        )
        let beforeCustom = upgrades.inboundFrames
        if
            case let .failure(error as ViewerRelayClientError) = await client.sendCommand(customModelFork, paneId: "", timeout: 0.2),
            case let .commandFailed(message) = error {
            #expect(message.contains("Model and Reasoning Effort"))
        } else {
            Issue.record("Custom Fork model options must be refused before transmission to an older Host")
        }
        #expect(upgrades.inboundFrames == beforeCustom)
        try await upgrades.send(.sessionState(.init(pairId: connection.id, paneStates: [:], supportsAgentHandoff: true, supportsSameAgentContextFork: true, supportsAgentForkModelCustomization: true)))
        try #require(await waitUntil { client.hostSupportsAgentForkModelCustomization })
        try await upgrades.send(.sessionState(.init(pairId: connection.id, paneStates: [:], supportsAgentHandoff: true)))
        try #require(await waitUntil { !client.hostSupportsSameAgentContextFork && !client.hostSupportsAgentForkModelCustomization })
        try await upgrades.send(.sessionState(.init(pairId: connection.id, paneStates: [:], supportsSameAgentContextFork: true, supportsAgentForkModelCustomization: true)))
        try #require(await waitUntil { client.hostSupportsSameAgentContextFork && client.hostSupportsAgentForkModelCustomization })
        try await upgrades.send(.hostDisconnected)
        try #require(await waitUntil { !client.isHostConnected })
        #expect(!client.hostSupportsSameAgentContextFork)
        #expect(!client.hostSupportsAgentForkModelCustomization)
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
        try await upgrades.send(.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: "")))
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
        try await upgrades.send(.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: "")))
        try #require(await waitUntil { client.isHostConnected })
        #expect(!client.hasReceivedSessionState)
        try await upgrades.send(.sessionState(.init(pairId: "workflow-pair", paneStates: [:], agentWorkflowVersion: AgentWorkflowWire.version - 1)))
        try #require(await waitUntil { client.hasReceivedSessionState && client.hostAgentWorkflowVersion == AgentWorkflowWire.version - 1 })
        let legacyResult = await client.sendCommand(ManageAgentWorkflows(.checkInStep(runID: UUID(), invocationID: UUID(), expectedRevision: 1)), paneId: "")
        if case let .failure(error) = legacyResult {
            #expect(error.localizedDescription.contains("Update the Host Mac"))
        } else {
            Issue.record("Expected older Host workflow protocol version to reject checkInStep")
        }
        try await upgrades.send(.sessionState(.init(pairId: "workflow-pair", paneStates: [:], agentWorkflowVersion: AgentWorkflowWire.version)))
        try #require(await waitUntil { client.hostAgentWorkflowVersion == AgentWorkflowWire.version })
        #expect(client.hostAgentWorkflowVersion == AgentWorkflowWire.version)
        #expect(!client.hostSupportsWorkflowDirectoryGuard)
        #expect(client.hostHomeDirectory == nil)
        #expect(client.diagnosticSessionState?.agentWorkflowVersion == AgentWorkflowWire.version)

        try await upgrades.send(.sessionState(.init(
            pairId: "workflow-pair",
            paneStates: [:],
            homeDirectory: "/Users/remote-host",
            agentWorkflowVersion: AgentWorkflowWire.version,
            supportsWorkflowDirectoryGuard: true,
            roomWorkflowProtocolVersion: AgentWorkflowWire.roomWorkflowVersion,
            supportsRemoteWorkflowModels: true
        )))
        try #require(await waitUntil {
            client.hostSupportsWorkflowDirectoryGuard
                && client.hostHomeDirectory == "/Users/remote-host"
                && client.hostSupportsRemoteWorkflowModels
        })

        // Disconnect resets remote-model capability; reconnecting to an older Host omitting
        // `supportsRemoteWorkflowModels` must fail closed before sending any remote model RPC (#5).
        try await upgrades.send(.hostDisconnected)
        try #require(await waitUntil { !client.isHostConnected })
        #expect(!client.hostSupportsWorkflowDirectoryGuard)
        #expect(!client.hostSupportsRemoteWorkflowModels)

        try await upgrades.send(.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: "")))
        try #require(await waitUntil { client.isHostConnected })
        try await upgrades.send(.sessionState(.init(
            pairId: "workflow-pair",
            paneStates: [:],
            agentWorkflowVersion: AgentWorkflowWire.version,
            roomWorkflowProtocolVersion: AgentWorkflowWire.roomWorkflowVersion
        )))
        try #require(await waitUntil { client.hasReceivedSessionState && client.hostRoomWorkflowVersion == AgentWorkflowWire.roomWorkflowVersion })
        #expect(!client.hostSupportsRemoteWorkflowModels)

        let oldLaunchResult = await client.sendCommand(
            ManageAgentWorkflows(
                .remoteLaunchModelCatalog(
                    roomID: UUID(),
                    targetHostID: UUID(),
                    pluginID: "codex",
                    providerID: nil,
                    refresh: false,
                    workingDirectory: "/work/shared"
                ),
                roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
            ),
            paneId: ""
        )
        if case let .failure(error) = oldLaunchResult {
            #expect(error.localizedDescription.contains("Update the Host Mac"))
        } else {
            Issue.record("Expected downgraded v1 Host without supportsRemoteWorkflowModels to reject remoteLaunchModelCatalog before sending")
        }

        let oldDelegatedResult = await client.sendCommand(
            ManageAgentWorkflows(
                .remoteWorkflow(.launchModelCatalog(
                    roomID: UUID(),
                    pluginID: "codex",
                    providerID: nil,
                    refresh: false,
                    workingDirectory: "/work/shared"
                )),
                roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
            ),
            paneId: ""
        )
        if case let .failure(error) = oldDelegatedResult {
            #expect(error.localizedDescription.contains("Update the Host Mac"))
        } else {
            Issue.record("Expected downgraded v1 Host without supportsRemoteWorkflowModels to reject delegated launchModelCatalog before sending")
        }
        #expect(client.hostHomeDirectory == nil)
    }

    @Test("Preset max rounds capability gates custom values and resets on disconnect and host switch")
    func presetMaxRoundsCapabilityLifecycleAndFailClosed() async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }
        let e2ee = try await E2EEService()
        let client = ViewerRelayClient()
        let url = try #require(URL(string: "ws://127.0.0.1:\(server.port)"))
        await client.connect(serverURL: url, pairId: "pair-a", deviceId: "viewer-max-rounds", deviceName: "Viewer", publicKey: e2ee.publicKey.base64EncodedString(), publicKeyId: e2ee.keyId, e2eeService: e2ee)
        defer { Task { await client.disconnect() } }
        try #require(await waitUntil { upgrades.value == 1 && client.state.isConnected })
        try await upgrades.send(.peerHello(.init(appVersion: "3.1.70", minRequiredPartnerVersion: "")))
        try #require(await waitUntil { client.isHostConnected })

        // 1. Updated Host advertises supportsPresetMaxRounds == true.
        try await upgrades.send(.sessionState(.init(
            pairId: "pair-a",
            paneStates: [:],
            agentWorkflowVersion: AgentWorkflowWire.version,
            roomWorkflowProtocolVersion: AgentWorkflowWire.roomWorkflowVersion,
            supportsWorkflowEnhancements: true,
            supportsRequiredStartRoomID: true,
            supportsPresetMaxRounds: true
        )))
        try #require(await waitUntil { client.hostSupportsPresetMaxRounds })

        // 2. Host disconnect resets hostSupportsPresetMaxRounds immediately.
        try await upgrades.send(.hostDisconnected)
        try #require(await waitUntil { !client.isHostConnected })
        #expect(!client.hostSupportsPresetMaxRounds)

        // 3. Reconnecting to v3.1.69 Host (supportsWorkflowEnhancements: true, supportsPresetMaxRounds: nil) fails closed on custom maximumRounds.
        try await upgrades.send(.peerHello(.init(appVersion: "3.1.69", minRequiredPartnerVersion: "")))
        try #require(await waitUntil { client.isHostConnected })
        try await upgrades.send(.sessionState(.init(
            pairId: "pair-a",
            paneStates: [:],
            agentWorkflowVersion: AgentWorkflowWire.version,
            roomWorkflowProtocolVersion: AgentWorkflowWire.roomWorkflowVersion,
            supportsWorkflowEnhancements: true,
            supportsRequiredStartRoomID: true,
            supportsPresetMaxRounds: nil
        )))
        try #require(await waitUntil { client.hasReceivedSessionState && client.hostSupportsWorkflowEnhancements })
        #expect(!client.hostSupportsPresetMaxRounds)

        let customStart = ManageAgentWorkflows(
            .start(
                definitionID: AgentWorkflowScenario.feature.presetID,
                expectedRevision: AgentWorkflowScenario.currentVersion,
                requestID: UUID(),
                authorizationExpiresAt: Date().addingTimeInterval(600),
                presetOptions: .init(maximumRounds: 5),
                startRoomID: UUID()
            ),
            roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion,
            workflowEnhancementsVersion: AgentWorkflowWire.enhancementsVersion
        )
        let blocked = await client.sendCommand(customStart, paneId: "")
        if case let .failure(error) = blocked {
            #expect(error.localizedDescription.contains("Update the Host Mac"))
        } else {
            Issue.record("Expected v3.1.69 Host without supportsPresetMaxRounds to fail closed on custom maximumRounds")
        }

        // 4. Re-enable on pair-a, then disconnect & connect to pair-b -> resets hostSupportsPresetMaxRounds to false.
        try await upgrades.send(.sessionState(.init(
            pairId: "pair-a",
            paneStates: [:],
            agentWorkflowVersion: AgentWorkflowWire.version,
            supportsWorkflowEnhancements: true,
            supportsPresetMaxRounds: true
        )))
        try #require(await waitUntil { client.hostSupportsPresetMaxRounds })
        await client.disconnect()
        #expect(!client.hostSupportsPresetMaxRounds)
        await client.connect(serverURL: url, pairId: "pair-b", deviceId: "viewer-max-rounds", deviceName: "Viewer", publicKey: e2ee.publicKey.base64EncodedString(), publicKeyId: e2ee.keyId, e2eeService: e2ee)
        #expect(!client.hostSupportsPresetMaxRounds)
    }

    @Test("Resource Room attribution capability resets on disconnect/switch and blocks sourceRoomID on older Hosts")
    func resourceRoomAttributionCapabilityLifecycleAndFailClosed() async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }
        let e2ee = try await E2EEService()
        let client = ViewerRelayClient()
        let url = try #require(URL(string: "ws://127.0.0.1:\(server.port)"))
        await client.connect(serverURL: url, pairId: "pair-a", deviceId: "viewer-room-attr", deviceName: "Viewer", publicKey: e2ee.publicKey.base64EncodedString(), publicKeyId: e2ee.keyId, e2eeService: e2ee)
        defer { Task { await client.disconnect() } }
        try #require(await waitUntil { upgrades.value == 1 && client.state.isConnected })
        try await upgrades.send(.peerHello(.init(appVersion: "3.1.80", minRequiredPartnerVersion: "")))
        try #require(await waitUntil { client.isHostConnected })

        let session = ResourceRoom(id: UUID(), name: "work", directory: "/tmp")
        let catalog = IndependentResourceCatalog(rooms: [session], files: [], browsers: [], simulators: [])

        // 1. Updated Host advertises supportsResourceRoomAttribution == true.
        try await upgrades.send(.sessionState(.init(
            pairId: "pair-a",
            paneStates: [:],
            independentResources: catalog,
            supportsResourceRoomAttribution: true
        )))
        try #require(await waitUntil { client.hostSupportsIndependentResources && client.hostSupportsResourceRoomAttribution })

        // 2. Host disconnect resets hostSupportsResourceRoomAttribution immediately.
        try await upgrades.send(.hostDisconnected)
        try #require(await waitUntil { !client.isHostConnected })
        #expect(!client.hostSupportsResourceRoomAttribution)

        // 3. Older Host with independentResources != nil but supportsResourceRoomAttribution == nil fails closed on sourceRoomID.
        try await upgrades.send(.peerHello(.init(appVersion: "3.1.79", minRequiredPartnerVersion: "")))
        try #require(await waitUntil { client.isHostConnected })
        try await upgrades.send(.sessionState(.init(
            pairId: "pair-a",
            paneStates: [:],
            independentResources: catalog,
            supportsResourceRoomAttribution: nil
        )))
        try #require(await waitUntil { client.hasReceivedSessionState && client.hostSupportsIndependentResources })
        #expect(!client.hostSupportsResourceRoomAttribution)

        let roomRequest = ResourceTabRequest(
            sessionID: session.id,
            operation: .open(kind: .browser, location: "https://example.com"),
            sourceRoomID: UUID()
        )
        do {
            _ = try await ResourceTabClient.request(roomRequest, client: client)
            Issue.record("Expected ResourceTabClient to reject sourceRoomID on older Host")
        } catch {
            #expect(error.localizedDescription.contains("Update the Host Mac"))
        }

        let commandResult = await client.sendCommand(roomRequest, paneId: "")
        if case let .failure(error) = commandResult {
            #expect(error.localizedDescription.contains("Update the Host Mac"))
        } else {
            Issue.record("Expected ViewerRelayClient.sendCommand to reject sourceRoomID on older Host")
        }

        // 4. Re-enable on pair-a, then disconnect & switch to pair-b -> resets to false.
        try await upgrades.send(.sessionState(.init(
            pairId: "pair-a",
            paneStates: [:],
            independentResources: catalog,
            supportsResourceRoomAttribution: true
        )))
        try #require(await waitUntil { client.hostSupportsResourceRoomAttribution })
        await client.disconnect()
        #expect(!client.hostSupportsResourceRoomAttribution)
        await client.connect(serverURL: url, pairId: "pair-b", deviceId: "viewer-room-attr", deviceName: "Viewer", publicKey: e2ee.publicKey.base64EncodedString(), publicKeyId: e2ee.keyId, e2eeService: e2ee)
        #expect(!client.hostSupportsResourceRoomAttribution)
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
        try await upgrades.send(.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: "")))
        try await upgrades.send(.sessionState(.init(pairId: connection.id, paneStates: [:])))
        try #require(await waitUntil { client.isHostConnected })
        try #require(await waitUntil { upgrades.inboundFrames >= 2 })
        let before = upgrades.inboundFrames
        let request = ManageRoomNotes(roomID: UUID(), operation: .list)
        if
            case let .failure(error as ViewerRelayClientError) = await client.sendCommand(request, paneId: "", timeout: 0.2),
            case let .commandFailed(message) = error {
            #expect(message.contains("Update the Host"))
            #expect(!message.localizedCaseInsensitiveContains("room"))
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
        #expect(!client.hostSupportsRoomNotePinning && !client.roomNotesAccess(roomID: request.roomID).supportsPinning())
        let reminderRequest = ManageRoomNotes(roomID: request.roomID, operation: .setReminderDate(id: UUID(), date: RoomNoteDate(year: 2_026, month: 12, day: 12), expectedDate: nil))
        let beforeReminder = upgrades.inboundFrames
        if case let .failure(ViewerRelayClientError.commandFailed(message)) = await client.sendCommand(reminderRequest, paneId: "", timeout: 0.2) {
            #expect(!message.localizedCaseInsensitiveContains("room"))
        } else {
            Issue.record("Reminder writes must not reach an old Host")
        }
        let pinRequest = ManageRoomNotes(roomID: request.roomID, operation: .setPinned(id: UUID(), pinned: true))
        if case let .failure(ViewerRelayClientError.commandFailed(message)) = await client.sendCommand(pinRequest, paneId: "", timeout: 0.2) {
            #expect(!message.localizedCaseInsensitiveContains("room"))
        } else {
            Issue.record("Pin writes must not reach an old Host")
        }
        let pinnedImport = ManageRoomNotes(
            roomID: request.roomID,
            operation: .importLegacy([.init(id: UUID(), text: "Pinned", createdAt: .distantPast, updatedAt: .distantPast, pinnedAt: .distantPast)])
        )
        if case let .failure(ViewerRelayClientError.commandFailed(message)) = await client.sendCommand(pinnedImport, paneId: "", timeout: 0.2) {
            #expect(!message.localizedCaseInsensitiveContains("room"))
        } else {
            Issue.record("Pinned legacy imports must not reach an old Host")
        }
        #expect(upgrades.inboundFrames == beforeReminder)
        let statusRequest = ManageRoomNotes(roomID: request.roomID, operation: .setStatus(id: UUID(), status: .pendingAcceptance))
        let beforeStatus = upgrades.inboundFrames
        if case let .failure(ViewerRelayClientError.commandFailed(message)) = await client.sendCommand(statusRequest, paneId: "", timeout: 0.2) {
            #expect(!message.localizedCaseInsensitiveContains("room"))
        } else {
            Issue.record("New status writes must not reach an old Host")
        }
        #expect(upgrades.inboundFrames == beforeStatus)
        let syncRequest = ManageRoomNotes(roomID: request.roomID, operation: .synchronize(knownContentIDs: [:]))
        #expect(!client.hostSupportsRoomNoteSync)
        if case let .failure(ViewerRelayClientError.commandFailed(message)) = await client.sendCommand(syncRequest, paneId: "", timeout: 0.2) {
            #expect(!message.localizedCaseInsensitiveContains("room"))
        } else {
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
        try await upgrades.send(.sessionState(.init(pairId: connection.id, paneStates: [:], roomNotesRevision: revision, supportsRoomNoteCompletion: true, supportsRoomNoteStatus: true, supportsRoomNoteDates: true, supportsRoomNotePinning: true)))
        try #require(await waitUntil { client.hostSupportsRoomNoteStatus })
        #expect(client.hostSupportsRoomNoteDates && client.roomNotesAccess(roomID: request.roomID).supportsDates())
        #expect(client.hostSupportsRoomNotePinning && client.roomNotesAccess(roomID: request.roomID).supportsPinning())
        if case .failure(ViewerRelayClientError.timeout) = await client.sendCommand(reminderRequest, paneId: "", timeout: 0.2) { }
        else {
            Issue.record("Capable Hosts should receive reminder writes")
        }
        if case .failure(ViewerRelayClientError.timeout) = await client.sendCommand(pinRequest, paneId: "", timeout: 0.2) {
            // Expected timeout while waiting for capable Host reply.
        } else {
            Issue.record("Capable Hosts should receive pin writes")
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
        #expect(!client.hostSupportsRoomNotePinning)
        #expect(!client.hostSupportsRoomNoteStatus)
        #expect(!client.hostSupportsRoomNoteSync)
        #expect(!client.hostSupportsRoomNoteCatalog && client.roomNotesCache.epoch != cacheEpoch)
    }

    @Test("Stale remote Agent tab move fails preflight with Folder wording and zero transmission")
    func staleRemoteAgentTabMoveUsesFolderWording() async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }
        let e2ee = try await E2EEService()
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let connection = ViewerConnection(
            pairedDevice: .init(
                id: "move-pair",
                hostName: "Host",
                username: "test",
                partnerPublicKey: key.base64EncodedString(),
                partnerPublicKeyId: "host-key"
            ),
            e2eeService: e2ee
        )
        let client = connection.relayClient
        try await connection.connect(
            serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")),
            deviceId: "move-viewer",
            deviceName: "Viewer",
            publicKey: e2ee.publicKey.base64EncodedString(),
            publicKeyId: e2ee.keyId
        )
        defer { Task { await connection.disconnect() } }
        try #require(await waitUntil { upgrades.value == 1 && client.state.isConnected })
        try await upgrades.send(.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: "")))

        let hostID = UUID()
        let targetID = UUID()
        let source = WorkspacePaneIdentity(serverID: "10:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        var pane = PaneState(paneId: "%1", sessionName: "from", tmuxWindowId: "@1", workspaceIdentity: source)
        pane.agentSession = .init(paneId: "%1", pluginID: "codex")
        let rooms = [
            ResourceRoom(id: source.sessionID, name: "from", directory: "/repo"),
            ResourceRoom(id: targetID, name: "to", directory: "/repo"),
        ]
        try await upgrades.send(.sessionState(.init(
            pairId: connection.id,
            paneStates: ["%1": pane],
            workspaceIdentity: .init(hostID: hostID, serverID: source.serverID),
            hasAuthoritativePaneSnapshot: true,
            supportsWorkspaceInputIdentity: true,
            independentResources: .init(rooms: rooms),
            agentTabMoves: .init(paneIDs: [source.paneID], roomIDs: [source.sessionID, targetID], disappearingRoomIDs: [])
        )))
        try #require(await waitUntil { client.isHostConnected && client.workspaceInputState.agentTabMoveOptions(for: pane) != nil })
        let options = try #require(client.workspaceInputState.agentTabMoveOptions(for: pane))
        let move = options.request(.room(targetID))

        // Destination folder disappears before sendCommand runs.
        try await upgrades.send(.sessionState(.init(
            pairId: connection.id,
            paneStates: ["%1": pane],
            workspaceIdentity: .init(hostID: hostID, serverID: source.serverID),
            hasAuthoritativePaneSnapshot: true,
            supportsWorkspaceInputIdentity: true,
            independentResources: .init(rooms: [rooms[0]]),
            agentTabMoves: .init(paneIDs: [source.paneID], roomIDs: [source.sessionID], disappearingRoomIDs: [])
        )))
        try #require(await waitUntil { !client.workspaceInputState.canMoveAgentTab(move, paneID: "%1") })

        let before = upgrades.inboundFrames
        if
            case let .failure(error as ViewerRelayClientError) = await client.sendCommand(move, paneId: "%1", timeout: 0.2),
            case let .commandFailed(message) = error {
            #expect(message == "The Agent or folder changed. Refresh the tabs and try again.")
        } else {
            Issue.record("Stale remote move must fail local preflight before reaching Host")
        }
        #expect(upgrades.inboundFrames == before)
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
        let hello = WebSocketMessage.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: ""))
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

    @Test("Bulk completed workflow acknowledgement requires Host capability while legacy completed-only MarkHandled still reaches older Hosts")
    func bulkWorkflowAcknowledgeRequiresHostCapability() async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }
        let e2ee = try await E2EEService()
        let hostKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let connection = ViewerConnection(
            pairedDevice: .init(
                id: "bulk-ack-pair",
                hostName: "Host",
                username: "test",
                partnerPublicKey: hostKey.base64EncodedString(),
                partnerPublicKeyId: "host-key"
            ),
            e2eeService: e2ee
        )
        let client = connection.relayClient
        try await connection.connect(
            serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")),
            deviceId: "viewer",
            deviceName: "Viewer",
            publicKey: e2ee.publicKey.base64EncodedString(),
            publicKeyId: e2ee.keyId
        )
        defer { Task { await connection.disconnect() } }
        try #require(await waitUntil { upgrades.value == 1 && client.state.isConnected })

        let hostID = UUID()
        let pane = PaneState(paneId: "%1", sessionName: "work", agentSession: .init(paneId: "%1", state: .doneWorking(summary: "Done")))
        let bulkCommand = ManageAgentWorkflows(.acknowledgeCompletedNotifications(upToSequence: 7), expectedHostID: hostID)
        let hello = WebSocketMessage.peerHello(.init(appVersion: "3.1.54", minRequiredPartnerVersion: ""))
        try await upgrades.send(hello)

        for support in [nil, false, true, nil] as [Bool?] {
            let state = SessionStateMessage(
                pairId: connection.id,
                paneStates: [pane.paneId: pane],
                agentWorkflowVersion: AgentWorkflowWire.version,
                supportsAcknowledgeCompletedWorkflows: support
            )
            try await upgrades.send(.sessionState(state))
            try #require(await waitUntil {
                client.isHostConnected
                    && client.hostAgentWorkflowVersion == AgentWorkflowWire.version
                    && client.hostSupportsAcknowledgeCompletedWorkflows == (support == true)
            })
            let framesBefore = upgrades.inboundFrames
            let result = await client.sendCommand(bulkCommand, paneId: "", timeout: 0.2)
            if support == true {
                if case .failure(ViewerRelayClientError.timeout) = result { } else {
                    Issue.record("A capable Host should receive bulk completed workflow acknowledgement")
                }
                #expect(await waitUntil { upgrades.inboundFrames > framesBefore })
            } else if
                case let .failure(error as ViewerRelayClientError) = result,
                case let .commandFailed(message) = error {
                #expect(message.contains("Update the Host Mac"))
                #expect(upgrades.inboundFrames == framesBefore)
            } else {
                Issue.record("Bulk completed workflow acknowledgement reached a Host without capability support")
            }
        }

        // P2-3: completionID-guarded MarkHandled is blocked on older Hosts lacking capability,
        // while unconditional MarkHandled(completedAttentionOnly: true) still reaches older Hosts.
        let framesBeforeGuardedMark = upgrades.inboundFrames
        let guardedMarkResult = await client.sendCommand(
            MarkHandled(expectedCompletionID: UUID(), completedAttentionOnly: true),
            paneId: pane.paneId,
            timeout: 0.2
        )
        if
            case let .failure(error as ViewerRelayClientError) = guardedMarkResult,
            case let .commandFailed(message) = error {
            #expect(message.contains("Update the Host Mac"))
            #expect(upgrades.inboundFrames == framesBeforeGuardedMark)
        } else {
            Issue.record("completionID-guarded MarkHandled reached a Host without capability support")
        }

        let framesBeforeLegacyMark = upgrades.inboundFrames
        let legacyMarkResult = await client.sendCommand(
            MarkHandled(completedAttentionOnly: true),
            paneId: pane.paneId,
            timeout: 0.2
        )
        if case .failure(ViewerRelayClientError.timeout) = legacyMarkResult { } else {
            Issue.record("Unconditional completed-only MarkHandled should reach an older Host")
        }
        #expect(await waitUntil { upgrades.inboundFrames > framesBeforeLegacyMark })

        // Capable Host accepts completionID-guarded MarkHandled, and disconnect resets capability cleanly.
        try await upgrades.send(.sessionState(.init(
            pairId: connection.id,
            paneStates: [pane.paneId: pane],
            agentWorkflowVersion: AgentWorkflowWire.version,
            supportsAcknowledgeCompletedWorkflows: true
        )))
        try #require(await waitUntil { client.hostSupportsAcknowledgeCompletedWorkflows })
        let framesBeforeCapableGuardedMark = upgrades.inboundFrames
        let capableGuardedResult = await client.sendCommand(
            MarkHandled(expectedCompletionID: UUID(), completedAttentionOnly: true),
            paneId: pane.paneId,
            timeout: 0.2
        )
        if case .failure(ViewerRelayClientError.timeout) = capableGuardedResult { } else {
            Issue.record("A capable Host should receive completionID-guarded MarkHandled")
        }
        #expect(await waitUntil { upgrades.inboundFrames > framesBeforeCapableGuardedMark })
        try await upgrades.send(.hostDisconnected)
        try #require(await waitUntil { !client.isHostConnected })
        #expect(!client.hostSupportsAcknowledgeCompletedWorkflows)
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
        let hello = WebSocketMessage.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: ""))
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

    @Test("New Viewer blocks remote SetWindowName and SyncAgentSessionTitle against an old Host lacking agentControlProtocolVersion >= 2", arguments: [false, true])
    func oldHostBlocksRemoteTabRenameAndSync(hasCapturedTarget: Bool) async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }
        let e2ee = try await E2EEService()
        let client = ViewerRelayClient(pingIntervalSeconds: 60, pongTimeoutSeconds: 10)
        let pairID = "old-host-rename-\(hasCapturedTarget)"
        try await client.connect(
            serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")),
            pairId: pairID, deviceId: "viewer", deviceName: "Viewer",
            publicKey: e2ee.publicKey.base64EncodedString(), publicKeyId: e2ee.keyId,
            e2eeService: e2ee, partnerPublicKey: nil, partnerPublicKeyId: nil
        )
        defer { Task { await client.disconnect() } }
        try #require(await waitUntil { upgrades.value == 1 && client.state.isConnected })

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let pane = PaneState(paneId: "%1", sessionName: "work", windowIndex: 0, tmuxWindowId: "@1", workspaceIdentity: workspace)
        let hello = WebSocketMessage.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: ""))
        // Old Host omits `agentControlProtocolVersion`.
        let oldHostState = WebSocketMessage.sessionState(.init(
            pairId: pairID,
            paneStates: [pane.paneId: pane],
            workspaceIdentity: .init(hostID: UUID(), serverID: workspace.serverID),
            supportsWorkspaceInputIdentity: true
        ))
        try await upgrades.send(hello)
        try await upgrades.send(oldHostState)
        try #require(await waitUntil { client.isHostConnected && client.hasReceivedSessionState })
        #expect(!client.workspaceInputState.supportsGuardedAgentControl)

        let target: AgentSessionControlTarget? = hasCapturedTarget
            ? .init(workspacePane: workspace, pluginID: "codex", runtimeID: "r1", conversationID: "thr-A")
            : nil
        let renameResult = await client.sendCommand(
            SetWindowName(windowId: "@1", name: "Tab", expectedAgentTarget: target),
            paneId: ""
        )
        guard case let .failure(ViewerRelayClientError.commandFailed(renameMsg)) = renameResult else {
            Issue.record("Expected old-host SetWindowName rejection, got \(renameResult)")
            return
        }
        #expect(renameMsg.contains("Update the Host Mac"))

        let syncResult = await client.sendCommand(
            SyncAgentSessionTitle(
                windowId: "@1",
                expectedTitle: "Tab",
                target: .init(workspacePane: workspace, pluginID: "codex", runtimeID: "r1", conversationID: "thr-A")
            ),
            paneId: ""
        )
        guard case let .failure(ViewerRelayClientError.commandFailed(syncMsg)) = syncResult else {
            Issue.record("Expected old-host SyncAgentSessionTitle rejection, got \(syncResult)")
            return
        }
        #expect(syncMsg.contains("Update the Host Mac"))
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
        let hello = WebSocketMessage.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: ""))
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

    @Test("Resource-only SetSessionPinned validates resourceSessionID and transmits without a tmux pane binding")
    func resourceOnlySetSessionPinnedValidation() async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }
        let e2ee = try await E2EEService()
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let connection = ViewerConnection(
            pairedDevice: .init(
                id: "pin-resource-pair",
                hostName: "Host",
                username: "test",
                partnerPublicKey: key.base64EncodedString(),
                partnerPublicKeyId: "host-key"
            ),
            e2eeService: e2ee
        )
        let client = connection.relayClient
        try await connection.connect(
            serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")),
            deviceId: "pin-viewer",
            deviceName: "Viewer",
            publicKey: e2ee.publicKey.base64EncodedString(),
            publicKeyId: e2ee.keyId
        )
        defer { Task { await connection.disconnect() } }
        try #require(await waitUntil { upgrades.value == 1 && client.state.isConnected })
        try await upgrades.send(.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: "")))

        let resourceID = UUID()
        let resourceRoom = ResourceRoom(id: resourceID, name: "notes-only", directory: "/tmp")
        try await upgrades.send(.sessionState(.init(
            pairId: connection.id,
            paneStates: [:],
            supportsSessionPinning: true,
            workspaceIdentity: .init(hostID: UUID(), serverID: nil),
            supportsWorkspaceInputIdentity: true,
            independentResources: .init(rooms: [resourceRoom])
        )))
        try #require(await waitUntil { client.isHostConnected && client.resourceRooms == [resourceRoom] && client.workspaceInputState.supportsIdentity })
        try #require(await waitUntil { upgrades.inboundFrames >= 2 })
        #expect(client.workspaceInputState.sessionBinding(name: "notes-only") == .unavailable)

        // Missing resourceSessionID fails locally because the resource-only room has no tmux pane binding.
        let beforeMissing = upgrades.inboundFrames
        let missingResult = await client.sendCommand(
            SetSessionPinned(sessionName: "notes-only", pinned: true),
            paneId: "",
            timeout: 0.15
        )
        if
            case let .failure(error as ViewerRelayClientError) = missingResult,
            case let .commandFailed(message) = error {
            #expect(message.contains("terminal changed"))
        } else {
            Issue.record("Resource-only SetSessionPinned without resourceSessionID must fail binding validation")
        }
        #expect(upgrades.inboundFrames == beforeMissing)

        // Mismatched resourceSessionID is rejected before sending.
        let mismatchedResult = await client.sendCommand(
            SetSessionPinned(sessionName: "notes-only", pinned: true, resourceSessionID: UUID()),
            paneId: "",
            timeout: 0.15
        )
        if
            case let .failure(error as ViewerRelayClientError) = mismatchedResult,
            case let .commandFailed(message) = error {
            #expect(message.contains("room changed"))
        } else {
            Issue.record("Mismatched resourceSessionID must be rejected locally")
        }
        #expect(upgrades.inboundFrames == beforeMissing)

        // Matching resourceSessionID passes client validation and sends the command frame over the wire
        // (MuteRelay does not reply, so the call times out after transmitting).
        let beforeValid = upgrades.inboundFrames
        let validResult = await client.sendCommand(
            SetSessionPinned(sessionName: "notes-only", pinned: true, resourceSessionID: resourceID),
            paneId: "",
            timeout: 0.15
        )
        if case let .failure(error as ViewerRelayClientError) = validResult, case .timeout = error {
            // Expected timeout against MuteRelay after transmitting the command frame.
        } else {
            Issue.record("Expected timeout against MuteRelay after transmitting SetSessionPinned")
        }
        #expect(upgrades.inboundFrames > beforeValid)
    }

    @Test("Captured RemoteRoomPinTarget refuses to pin a newly created same-named room after delayed execution")
    func capturedPinTargetRejectsSameNamedReplacementRoom() async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }
        let e2ee = try await E2EEService()
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let connection = ViewerConnection(
            pairedDevice: .init(
                id: "pin-target-pair",
                hostName: "Host",
                username: "test",
                partnerPublicKey: key.base64EncodedString(),
                partnerPublicKeyId: "host-key"
            ),
            e2eeService: e2ee
        )
        let client = connection.relayClient
        try await connection.connect(
            serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")),
            deviceId: "pin-target-viewer",
            deviceName: "Viewer",
            publicKey: e2ee.publicKey.base64EncodedString(),
            publicKeyId: e2ee.keyId
        )
        defer { Task { await connection.disconnect() } }
        try #require(await waitUntil { upgrades.value == 1 && client.state.isConnected })
        try await upgrades.send(.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: "")))

        let hostID = UUID()
        let oldResourceID = UUID()
        let oldResourceRoom = ResourceRoom(id: oldResourceID, name: "files", directory: "/tmp/old")
        let oldTmuxSessionID = UUID()
        let oldTmuxPane = PaneState(
            paneId: "%1",
            target: "dev:0.0",
            sessionName: "dev",
            windowIndex: 0,
            tmuxWindowId: "@1",
            currentPath: "/tmp/dev",
            isActive: true,
            isWindowActive: true,
            workspaceIdentity: .init(serverID: "1:1", sessionID: oldTmuxSessionID, windowID: UUID(), paneID: UUID())
        )

        // Snapshot 1: resource-only "files" (oldResourceID) and tmux "dev" (oldTmuxSessionID).
        try await upgrades.send(.sessionState(.init(
            pairId: connection.id,
            paneStates: ["%1": oldTmuxPane],
            supportsSessionPinning: true,
            workspaceIdentity: .init(hostID: hostID, serverID: "1:1"),
            supportsWorkspaceInputIdentity: true,
            independentResources: .init(rooms: [oldResourceRoom])
        )))
        try #require(await waitUntil {
            client.isHostConnected
                && client.resourceRooms == [oldResourceRoom]
                && client.workspaceInputState.supportsIdentity
        })
        try #require(await waitUntil { upgrades.inboundFrames >= 2 })

        // User opens More sheet and captures target identities from Snapshot 1.
        let snapshot1Rooms = RemoteRoom.groupWindows(
            TmuxWindow.groupPanes([oldTmuxPane]),
            resources: [oldResourceRoom]
        )
        let filesRoom = try #require(snapshot1Rooms.first { $0.sessionName == "files" })
        let devRoom = try #require(snapshot1Rooms.first { $0.sessionName == "dev" })
        let capturedFilesTarget = RemoteRoomPinTarget.capture(session: filesRoom, inputState: client.workspaceInputState)
        let capturedDevTarget = RemoteRoomPinTarget.capture(session: devRoom, inputState: client.workspaceInputState)
        #expect(capturedFilesTarget.resourceSessionID == oldResourceID)
        #expect(capturedFilesTarget.inputBinding == nil)
        #expect(capturedDevTarget.resourceSessionID == nil)
        #expect(capturedDevTarget.inputBinding != .unavailable)

        // Snapshot 2 arrives before More dismisses: Host created a NEW tmux session named "files"
        // (renaming oldResourceRoom to "files · <prefix>") and replaced "dev" with a new session ID.
        let renamedOldResource = ResourceRoom(
            id: oldResourceID,
            name: "files · \(oldResourceID.uuidString.prefix(8))",
            directory: "/tmp/old"
        )
        let newFilesSessionID = UUID()
        let newFilesPane = PaneState(
            paneId: "%2",
            target: "files:0.0",
            sessionName: "files",
            windowIndex: 0,
            tmuxWindowId: "@2",
            currentPath: "/tmp/new-files",
            isActive: true,
            isWindowActive: true,
            workspaceIdentity: .init(serverID: "1:1", sessionID: newFilesSessionID, windowID: UUID(), paneID: UUID())
        )
        let newDevSessionID = UUID()
        let newDevPane = PaneState(
            paneId: "%3",
            target: "dev:0.0",
            sessionName: "dev",
            windowIndex: 0,
            tmuxWindowId: "@3",
            currentPath: "/tmp/new-dev",
            isActive: true,
            isWindowActive: true,
            workspaceIdentity: .init(serverID: "1:1", sessionID: newDevSessionID, windowID: UUID(), paneID: UUID())
        )
        let newFilesResource = ResourceRoom(id: newFilesSessionID, name: "files", directory: "/tmp/new-files")
        try await upgrades.send(.sessionState(.init(
            pairId: connection.id,
            paneStates: ["%2": newFilesPane, "%3": newDevPane],
            supportsSessionPinning: true,
            workspaceIdentity: .init(hostID: hostID, serverID: "1:1"),
            supportsWorkspaceInputIdentity: true,
            independentResources: .init(rooms: [renamedOldResource, newFilesResource])
        )))
        try #require(await waitUntil { client.resourceRooms.contains(renamedOldResource) })

        let framesBeforeDelayedSend = upgrades.inboundFrames
        let filesResult = await client.sendCommand(
            capturedFilesTarget.command(pinned: true),
            paneId: "",
            timeout: 0.15,
            inputBinding: capturedFilesTarget.inputBinding
        )
        if
            case let .failure(error as ViewerRelayClientError) = filesResult,
            case let .commandFailed(message) = error {
            #expect(message.contains("room changed"))
        } else {
            Issue.record("Captured resource pin target must reject a newly created same-named room")
        }
        #expect(upgrades.inboundFrames == framesBeforeDelayedSend)

        let devResult = await client.sendCommand(
            capturedDevTarget.command(pinned: true),
            paneId: "",
            timeout: 0.15,
            inputBinding: capturedDevTarget.inputBinding
        )
        if
            case let .failure(error as ViewerRelayClientError) = devResult,
            case let .commandFailed(message) = error {
            #expect(message.contains("terminal changed"))
        } else {
            Issue.record("Captured tmux pin target must reject a replaced same-named tmux session")
        }
        #expect(upgrades.inboundFrames == framesBeforeDelayedSend)

        // Control: capturing from Snapshot 2 and sending against the unchanged room transmits normally.
        let currentDevRoom = try #require(RemoteRoom.groupWindows(TmuxWindow.groupPanes([newDevPane])).first)
        let currentDevTarget = RemoteRoomPinTarget.capture(session: currentDevRoom, inputState: client.workspaceInputState)
        let validResult = await client.sendCommand(
            currentDevTarget.command(pinned: true),
            paneId: "",
            timeout: 0.15,
            inputBinding: currentDevTarget.inputBinding
        )
        if case let .failure(error as ViewerRelayClientError) = validResult, case .timeout = error {
            // Expected timeout against MuteRelay after transmitting the command frame.
        } else {
            Issue.record("Unchanged captured target should transmit over the wire")
        }
        #expect(upgrades.inboundFrames > framesBeforeDelayedSend)
    }

    @Test("Foreground liveness probe reconnects a half-open socket without waiting for keepalive rounds")
    func foregroundLivenessProbeReconnectsHalfOpenSocket() async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }
        let e2ee = try await E2EEService()
        let client = ViewerRelayClient(
            pingIntervalSeconds: 60,
            pongTimeoutSeconds: 60,
            foregroundProbeTimeout: .milliseconds(250)
        )
        var interruptions = 0
        client.onTransportInterrupted = { interruptions += 1 }
        try await client.connect(
            serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")),
            pairId: "fg-probe-dead",
            deviceId: "viewer",
            deviceName: "Viewer",
            publicKey: e2ee.publicKey.base64EncodedString(),
            publicKeyId: e2ee.keyId,
            e2eeService: e2ee
        )
        defer { Task { await client.disconnect() } }

        try #require(await waitUntil { upgrades.value == 1 && client.state.isConnected })
        try await upgrades.send(.viewerRegistered(.init(success: true, hostDeviceName: "Host")))
        try await upgrades.send(.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: "")))
        try #require(await waitUntil { client.isHostConnected })

        let framesBeforeProbe = upgrades.inboundFrames
        await client.reconnectImmediately()
        #expect(await waitUntil { upgrades.inboundFrames > framesBeforeProbe })

        let reconnected = await waitUntil(timeout: .seconds(2)) { upgrades.value >= 2 && interruptions == 1 }
        #expect(reconnected, "Half-open socket should reconnect after foregroundProbeTimeout instead of waiting for 60s keepalive")
    }

    @Test("Foreground liveness probe preserves a healthy socket when an inbound frame arrives")
    func foregroundLivenessProbePreservesHealthySocket() async throws {
        let upgrades = UpgradeCounter()
        let server = try await MuteRelay.start(countingUpgradesInto: upgrades)
        defer { server.stop() }
        let e2ee = try await E2EEService()
        let client = ViewerRelayClient(
            pingIntervalSeconds: 60,
            pongTimeoutSeconds: 60,
            foregroundProbeTimeout: .milliseconds(300)
        )
        var interruptions = 0
        client.onTransportInterrupted = { interruptions += 1 }
        try await client.connect(
            serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")),
            pairId: "fg-probe-live",
            deviceId: "viewer",
            deviceName: "Viewer",
            publicKey: e2ee.publicKey.base64EncodedString(),
            publicKeyId: e2ee.keyId,
            e2eeService: e2ee
        )
        defer { Task { await client.disconnect() } }

        try #require(await waitUntil { upgrades.value == 1 && client.state.isConnected })
        try await upgrades.send(.viewerRegistered(.init(success: true, hostDeviceName: "Host")))
        try await upgrades.send(.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: "")))
        try #require(await waitUntil { client.isHostConnected })

        await client.reconnectImmediately()
        try await upgrades.send(.pong)
        try await Task.sleep(for: .milliseconds(550))

        #expect(upgrades.value == 1)
        #expect(interruptions == 0)
        #expect(client.isHostConnected)
    }

    @Test("Foreground liveness probe reconnects on time when socket writes are blocked, and stale write unwinds cannot tear down the replacement socket")
    func foregroundLivenessProbeReconnectsWhenWriteBlocked() async throws {
        let server = try BackpressureWebSocketServer()
        defer { server.stop() }
        let e2ee = try await E2EEService()
        let client = ViewerRelayClient(
            pingIntervalSeconds: 60,
            pongTimeoutSeconds: 60,
            foregroundProbeTimeout: .milliseconds(250)
        )
        var interruptions = 0
        client.onTransportInterrupted = { interruptions += 1 }
        try await client.connect(
            serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")),
            pairId: "fg-probe-blocked",
            deviceId: "viewer",
            deviceName: "Viewer",
            publicKey: e2ee.publicKey.base64EncodedString(),
            publicKeyId: e2ee.keyId,
            e2eeService: e2ee
        )
        defer { Task { await client.disconnect() } }

        try #require(await waitUntil { server.upgradeCount == 1 && client.state.isConnected })
        try server.send(.viewerRegistered(.init(success: true, hostDeviceName: "Host")), onConnection: 1)
        try server.send(.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: "")), onConnection: 1)
        try #require(await waitUntil { client.isHostConnected })

        // Fill the loopback send/receive buffers while the server stops reading
        // connection #1 so subsequent `task.send` calls block.
        let fillerPayload = String(repeating: "a", count: 256 * 1_024)
        var fillerTasks: [Task<Void, Never>] = []
        for _ in 0..<24 {
            fillerTasks.append(Task { await client.sendPushToken(fillerPayload) })
        }
        defer { fillerTasks.forEach { $0.cancel() } }

        // Confirm writes are actually backpressured before invoking foreground probe.
        var sentinelFinished = false
        let sentinelTask = Task {
            await client.sendPushToken("sentinel")
            sentinelFinished = true
        }
        defer { sentinelTask.cancel() }
        try await Task.sleep(for: .milliseconds(150))
        #expect(!sentinelFinished, "Expected socket writes to be blocked by backpressure")

        // Foreground probe must return immediately (not hang on the blocked `.ping` write)
        // and replace the connection after `foregroundProbeTimeout`.
        let probeStart = ContinuousClock.now
        await client.reconnectImmediately()
        #expect(ContinuousClock.now - probeStart < .milliseconds(150))

        let reconnected = await waitUntil(timeout: .seconds(2)) { server.upgradeCount >= 2 && interruptions == 1 }
        #expect(reconnected, "Blocked socket should reconnect within foregroundProbeTimeout")

        // Bring connection #2 up to Host-ready, then drain/close stale connection #1
        // so any late write errors or completions on socket #1 cannot disrupt socket #2.
        try server.send(.viewerRegistered(.init(success: true, hostDeviceName: "Host")), onConnection: 2)
        try server.send(.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: "")), onConnection: 2)
        try #require(await waitUntil { client.isHostConnected })

        server.drainAndClose(connection: 1)
        try await Task.sleep(for: .milliseconds(350))

        #expect(server.upgradeCount == 2)
        #expect(interruptions == 1)
        #expect(client.state.isConnected)
        #expect(client.isHostConnected)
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

/// A minimal loopback WebSocket server that accepts WebSocket upgrades and then
/// stays silent — never replying to pings or application frames so the client
/// half-open liveness watchdog fires. Each successful upgrade bumps the counter.
private struct MuteRelay {
    let server: LoopbackWebSocketServer
    var port: Int {
        server.port
    }

    static func start(countingUpgradesInto counter: UpgradeCounter) async throws -> MuteRelay {
        let server = try await LoopbackWebSocketServer.start(autoReplyPing: false) { ws in
            counter.increment(socket: ws)
            // Deliberately never send a pong or any frame: model a half-open socket.
            // Swallow inbound frames so nothing echoes back to clear `awaitingPong`.
            ws.onText { _, _ in counter.incrementInboundFrames() }
            ws.onBinary { _, _ in counter.incrementInboundFrames() }
        }
        return MuteRelay(server: server)
    }

    func stop() {
        server.stop()
    }
}

private enum MuteRelayError: Error {
    case noPort
}

/// Thread-safe counter of successful WebSocket upgrades.
final private class UpgradeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var frameCount = 0
    private var socket: LoopbackWebSocket?

    func increment(socket: LoopbackWebSocket) {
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

// MARK: - Backpressure loopback WebSocket server

/// Minimal RFC 6455 loopback server that completes the WebSocket handshake and
/// then deliberately stops reading accepted sockets (with a tiny `SO_RCVBUF`)
/// so client `URLSessionWebSocketTask.send` calls deterministically block.
final private class BackpressureWebSocketServer: @unchecked Sendable {
    let port: Int
    private let listenFD: Int32
    private let lock = NSLock()
    private var stopped = false
    private var acceptedFDs: [Int32] = []
    private var acceptTask: Task<Void, Never>?

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MuteRelayError.noPort }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var smallBuf: Int32 = 4_096
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &smallBuf, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw MuteRelayError.noPort
        }

        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &boundLen)
            }
        }
        guard nameResult == 0 else {
            close(fd)
            throw MuteRelayError.noPort
        }

        self.listenFD = fd
        self.port = Int(UInt16(bigEndian: bound.sin_port))
        self.acceptTask = Task.detached { [weak self] in
            self?.acceptLoop()
        }
    }

    var upgradeCount: Int {
        lock.withLock { acceptedFDs.count }
    }

    func send(_ message: WebSocketMessage, onConnection index: Int) throws {
        let fd: Int32? = lock.withLock {
            guard index >= 1, index <= acceptedFDs.count else { return nil }
            return acceptedFDs[index - 1]
        }
        let clientFD = try #require(fd)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let payload = try encoder.encode(message)
        let frame = Self.makeTextFrame(payload)
        Self.writeAll(fd: clientFD, data: frame)
    }

    func drainAndClose(connection index: Int) {
        let fd: Int32? = lock.withLock {
            guard index >= 1, index <= acceptedFDs.count else { return nil }
            let existing = acceptedFDs[index - 1]
            acceptedFDs[index - 1] = -1
            return existing
        }
        guard let fd, fd >= 0 else { return }
        var flags = fcntl(fd, F_GETFL, 0)
        flags |= O_NONBLOCK
        _ = fcntl(fd, F_SETFL, flags)
        var scratch = [UInt8](repeating: 0, count: 65_536)
        while Darwin.recv(fd, &scratch, scratch.count, 0) > 0 { }
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }

    func stop() {
        acceptTask?.cancel()
        let fds: [Int32] = lock.withLock {
            stopped = true
            let current = acceptedFDs
            acceptedFDs.removeAll()
            return current
        }
        shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
        for fd in fds where fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    private func acceptLoop() {
        while !Task.isCancelled {
            if lock.withLock({ stopped }) {
                break
            }
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 50)
            if ready <= 0 {
                continue
            }
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &clientLen)
                }
            }
            guard clientFD >= 0 else { continue }
            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var smallBuf: Int32 = 4_096
            setsockopt(clientFD, SOL_SOCKET, SO_RCVBUF, &smallBuf, socklen_t(MemoryLayout<Int32>.size))
            if Self.performWebSocketHandshake(fd: clientFD) {
                lock.withLock { acceptedFDs.append(clientFD) }
                // Deliberately stop reading `clientFD` so client sends hit TCP backpressure.
            } else {
                close(clientFD)
            }
        }
    }

    private static func performWebSocketHandshake(fd: Int32) -> Bool {
        var headerData = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        let separator = Data("\r\n\r\n".utf8)
        while headerData.range(of: separator) == nil, headerData.count < 16_384 {
            let n = Darwin.recv(fd, &buffer, buffer.count, 0)
            guard n > 0 else { return false }
            headerData.append(buffer, count: n)
        }
        guard let request = String(data: headerData, encoding: .utf8) else { return false }
        var key: String?
        for line in request.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "sec-websocket-key" {
                key = parts[1].trimmingCharacters(in: .whitespaces)
                break
            }
        }
        guard let key else { return false }
        let acceptDigest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        let acceptValue = Data(acceptDigest).base64EncodedString()
        let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acceptValue)\r\n\r\n"
        writeAll(fd: fd, data: Data(response.utf8))
        return true
    }

    private static func makeTextFrame(_ payload: Data) -> Data {
        var frame = Data([0x81])
        let count = payload.count
        if count < 126 {
            frame.append(UInt8(count))
        } else if count <= Int(UInt16.max) {
            frame.append(126)
            var len = UInt16(count).bigEndian
            withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        } else {
            frame.append(127)
            var len = UInt64(count).bigEndian
            withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        }
        frame.append(payload)
        return frame
    }

    private static func writeAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.send(fd, base.advanced(by: offset), raw.count - offset, 0)
                if written <= 0 {
                    break
                }
                offset += written
            }
        }
    }
}
