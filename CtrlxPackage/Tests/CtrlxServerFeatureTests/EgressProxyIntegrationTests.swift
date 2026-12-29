import CFNetwork
import CryptoKit
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Darwin
import Dependencies
import Foundation
import Network
import Testing
import Vapor
@testable import CtrlxServerFeature

@Suite("Egress Proxy Security, Policies and End-to-End Dual Protocol", .serialized)
struct EgressProxyIntegrationTests {
    // MARK: - Pairing Origin & Public-Key-Bound Authorization

    @Test("Only new standard pairings with verified key may authorize egress; key change revokes automatically")
    @MainActor
    func pairingOriginAndKeyRotationRevocation() {
        let preferences = PreferencesService.inMemory()
        let settings = withDependencies {
            $0[PreferencesService.self] = preferences
        } operation: {
            AppSettings()
        }

        // 1. Legacy pairing (`pairingOrigin == nil`) cannot be authorized.
        let legacyViewer = PairedViewer(
            id: "pair-legacy",
            deviceName: "Old Mac",
            partnerPublicKey: "key-legacy",
            partnerPublicKeyId: "kid-legacy",
            pairingOrigin: nil
        )
        settings.addPairing(legacyViewer)
        #expect(settings.setViewerEgressAuthorized(true, for: "pair-legacy") == false)
        #expect(settings.getPairing(id: "pair-legacy")?.isEgressAuthorized == false)

        // 2. Review invitation pairing cannot be authorized.
        let reviewViewer = PairedViewer(
            id: "pair-review",
            deviceName: "Reviewer",
            partnerPublicKey: "key-review",
            partnerPublicKeyId: "kid-review",
            pairingOrigin: .reviewInvitation
        )
        settings.addPairing(reviewViewer)
        #expect(settings.setViewerEgressAuthorized(true, for: "pair-review") == false)
        #expect(settings.getPairing(id: "pair-review")?.isEgressAuthorized == false)

        // 3. New standard pairing without partner key cannot be authorized yet.
        let standardPendingKey = PairedViewer(
            id: "pair-standard",
            deviceName: "Mac Studio",
            partnerPublicKey: "",
            partnerPublicKeyId: "",
            pairingOrigin: .standard
        )
        settings.addPairing(standardPendingKey)
        #expect(settings.setViewerEgressAuthorized(true, for: "pair-standard") == false)

        // 4. Standard-paired iPhone (`supportsEgressClient == nil` or `false`) MUST NOT be authorized (Review #11).
        withDependencies {
            $0[PreferencesService.self] = preferences
            $0[SecretsService.self] = .inMemory()
        } operation: {
            let e2ee = E2EEService(keyPair: StoredKeyPair.generateNew())
            let pairingManager = PairingManager(settings: settings, e2eeService: e2ee)
            pairingManager.updatePartnerPublicKey(deviceId: "pair-standard", publicKey: "pub-1", publicKeyId: "kid-1")

            // Before capability handshake -> ineligible.
            #expect(settings.setViewerEgressAuthorized(true, for: "pair-standard") == false)
            // Authenticated iPhone hello (`supportsEgressClient == false`) -> ineligible.
            settings.recordEgressClientCapability(false, pairID: "pair-standard", publicKey: "pub-1", keyID: "kid-1")
            #expect(settings.setViewerEgressAuthorized(true, for: "pair-standard") == false)
            #expect(settings.getPairing(id: "pair-standard")?.isEgressAuthorized == false)

            // Authenticated Mac hello (`supportsEgressClient == true`) -> becomes eligible and authorizes cleanly.
            settings.recordEgressClientCapability(true, pairID: "pair-standard", publicKey: "pub-1", keyID: "kid-1")
            #expect(settings.setViewerEgressAuthorized(true, for: "pair-standard") == true)
            #expect(settings.getPairing(id: "pair-standard")?.isEgressAuthorized == true)

            // 5. Same key refresh keeps capability and authorization intact.
            pairingManager.updatePartnerPublicKey(deviceId: "pair-standard", publicKey: "pub-1", publicKeyId: "kid-1")
            #expect(settings.getPairing(id: "pair-standard")?.isEgressAuthorized == true)
            #expect(settings.getPairing(id: "pair-standard")?.supportsEgressClient == true)

            // 6. Offline revocation still works even if capability was cleared or peer is offline.
            #expect(settings.setViewerEgressAuthorized(false, for: "pair-standard") == true)
            #expect(settings.getPairing(id: "pair-standard")?.isEgressAuthorized == false)
            #expect(settings.setViewerEgressAuthorized(true, for: "pair-standard") == true)

            // 7. Rotating partner public key automatically revokes egress authorization AND clears capability.
            pairingManager.updatePartnerPublicKey(deviceId: "pair-standard", publicKey: "pub-2", publicKeyId: "kid-2")
            #expect(settings.getPairing(id: "pair-standard")?.isEgressAuthorized == false)
            #expect(settings.getPairing(id: "pair-standard")?.egressAuthorization == nil)
            #expect(settings.getPairing(id: "pair-standard")?.supportsEgressClient == nil)
            #expect(settings.setViewerEgressAuthorized(true, for: "pair-standard") == false)
        }
    }

    @Test("Legacy pairing secondary confirmation enforces live Mac handshake, immutable key snapshot, revoke memory, key-rotation invalidation, and Codable round-trip")
    @MainActor
    func legacyPairingSecondaryConfirmationRulesAndPersistence() throws {
        // 1. Old persisted PairedViewer JSON (missing pairingOrigin / legacyPairingConfirmation / egressAuthorization)
        // decodes cleanly and fails closed for egress.
        let legacyJSON = """
        {
            "id": "pair-legacy-json",
            "deviceName": "Legacy Compute Mac",
            "partnerPublicKey": "legacy-pub-1",
            "partnerPublicKeyId": "legacy-kid-1",
            "pairedAt": 1700000000
        }
        """
        let decodedLegacy = try JSONDecoder().decode(PairedViewer.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.pairingOrigin == nil)
        #expect(decodedLegacy.legacyPairingConfirmation == nil)
        #expect(decodedLegacy.egressAuthorization == nil)
        #expect(decodedLegacy.isLegacyPairingConfirmed == false)
        #expect(decodedLegacy.isEligibleForEgressAuthorization == false)
        #expect(decodedLegacy.isEgressAuthorized == false)

        // 2. Even if an unconfirmed legacy viewer somehow holds a matching `egressAuthorization`,
        // `isEgressAuthorized` MUST remain false until `legacyPairingConfirmation` matches.
        let forgedUnconfirmed = PairedViewer(
            id: "pair-forged",
            deviceName: "Forged Legacy",
            partnerPublicKey: "legacy-pub-1",
            partnerPublicKeyId: "legacy-kid-1",
            supportsEgressClient: true,
            pairingOrigin: nil,
            legacyPairingConfirmation: nil,
            egressAuthorization: ViewerEgressAuthorization(
                partnerPublicKey: "legacy-pub-1",
                partnerPublicKeyId: "legacy-kid-1"
            )
        )
        #expect(forgedUnconfirmed.isEligibleForEgressAuthorization == false)
        #expect(forgedUnconfirmed.isEgressAuthorized == false)

        // 3. Review invitation is permanently blocked even if manually given matching confirmation & authorization.
        let forgedReview = PairedViewer(
            id: "pair-forged-review",
            deviceName: "Review Mac",
            partnerPublicKey: "rev-pub",
            partnerPublicKeyId: "rev-kid",
            supportsEgressClient: true,
            pairingOrigin: .reviewInvitation,
            legacyPairingConfirmation: LegacyPairingConfirmation(
                partnerPublicKey: "rev-pub",
                partnerPublicKeyId: "rev-kid"
            ),
            egressAuthorization: ViewerEgressAuthorization(
                partnerPublicKey: "rev-pub",
                partnerPublicKeyId: "rev-kid"
            )
        )
        #expect(forgedReview.isLegacyPairingConfirmed == false)
        #expect(forgedReview.isEligibleForEgressAuthorization == false)
        #expect(forgedReview.isEgressAuthorized == false)

        let preferences = PreferencesService.inMemory()
        try withDependencies {
            $0[PreferencesService.self] = preferences
            $0[SecretsService.self] = .inMemory()
        } operation: {
            let settings = AppSettings()
            let e2ee = E2EEService(keyPair: StoredKeyPair.generateNew())
            let pairingManager = PairingManager(settings: settings, e2eeService: e2ee)

            settings.addPairing(decodedLegacy)
            settings.addPairing(PairedViewer(
                id: "pair-review-live",
                deviceName: "Review Mac",
                partnerPublicKey: "rev-pub",
                partnerPublicKeyId: "rev-kid",
                supportsEgressClient: true,
                pairingOrigin: .reviewInvitation
            ))

            let epoch1 = UUID()
            let epoch2 = UUID()
            let initialRequest = LegacyPairingConfirmationRequest(
                viewerID: decodedLegacy.id,
                displayName: decodedLegacy.displayName,
                pairedAt: decodedLegacy.pairedAt,
                partnerPublicKey: decodedLegacy.partnerPublicKey,
                partnerPublicKeyId: decodedLegacy.partnerPublicKeyId,
                connectionEpoch: epoch1
            )
            let liveKey1Mac = LiveEgressClientState.connected(
                partnerPublicKey: "legacy-pub-1",
                partnerPublicKeyId: "legacy-kid-1",
                supportsEgressClient: true,
                connectionEpoch: epoch1
            )

            // Before authenticated Mac handshake is recorded (`supportsEgressClient == nil`), confirmation fails.
            #expect(decodedLegacy.canConfirmLegacyEgressUpgrade(liveState: liveKey1Mac) == false)
            #expect(LegacyPairingConfirmationRequest(viewer: decodedLegacy, liveState: liveKey1Mac) == nil)
            #expect(settings.confirmLegacyPairingAndAuthorizeEgress(initialRequest, liveState: liveKey1Mac) == .rejected(.peerCapabilityUnavailable))
            #expect(settings.getPairing(id: "pair-legacy-json")?.legacyPairingConfirmation == nil)
            #expect(settings.getPairing(id: "pair-legacy-json")?.egressAuthorization == nil)

            // Authenticated iPhone (`supportsEgressClient == false`) cannot confirm.
            settings.recordEgressClientCapability(false, pairID: "pair-legacy-json", publicKey: "legacy-pub-1", keyID: "legacy-kid-1")
            let liveIPhone = LiveEgressClientState.connected(
                partnerPublicKey: "legacy-pub-1",
                partnerPublicKeyId: "legacy-kid-1",
                supportsEgressClient: false,
                connectionEpoch: epoch1
            )
            #expect(settings.getPairing(id: "pair-legacy-json")?.canConfirmLegacyEgressUpgrade(liveState: liveIPhone) == false)
            #expect(settings.confirmLegacyPairingAndAuthorizeEgress(initialRequest, liveState: liveIPhone) == .rejected(.peerCapabilityUnavailable))

            // Authenticated Mac handshake recorded (`supportsEgressClient == true`), BUT currently OFFLINE ->
            // initial confirmation MUST be refused (Review #1).
            settings.recordEgressClientCapability(true, pairID: "pair-legacy-json", publicKey: "legacy-pub-1", keyID: "legacy-kid-1")
            let macLegacy = try #require(settings.getPairing(id: "pair-legacy-json"))
            #expect(macLegacy.canConfirmLegacyEgressUpgrade(liveState: .disconnected) == false)
            #expect(LegacyPairingConfirmationRequest(viewer: macLegacy, liveState: .disconnected) == nil)
            #expect(settings.confirmLegacyPairingAndAuthorizeEgress(initialRequest, liveState: .disconnected) == .rejected(.peerNotConnected))
            #expect(settings.setViewerEgressAuthorized(true, for: "pair-legacy-json") == false)
            #expect(settings.getPairing(id: "pair-legacy-json")?.legacyPairingConfirmation == nil)
            #expect(settings.getPairing(id: "pair-legacy-json")?.egressAuthorization == nil)

            // Review invitation is ALWAYS rejected even with a live Mac handshake.
            let reviewViewer = try #require(settings.getPairing(id: "pair-review-live"))
            let reviewLive = LiveEgressClientState.connected(
                partnerPublicKey: "rev-pub",
                partnerPublicKeyId: "rev-kid",
                supportsEgressClient: true,
                connectionEpoch: epoch1
            )
            let reviewReq = LegacyPairingConfirmationRequest(
                viewerID: reviewViewer.id,
                displayName: reviewViewer.displayName,
                pairedAt: reviewViewer.pairedAt,
                partnerPublicKey: reviewViewer.partnerPublicKey,
                partnerPublicKeyId: reviewViewer.partnerPublicKeyId,
                connectionEpoch: epoch1
            )
            #expect(reviewViewer.canConfirmLegacyEgressUpgrade(liveState: reviewLive) == false)
            #expect(LegacyPairingConfirmationRequest(viewer: reviewViewer, liveState: reviewLive) == nil)
            #expect(settings.confirmLegacyPairingAndAuthorizeEgress(reviewReq, liveState: reviewLive) == .rejected(.notEligible))

            // Snapshot key mismatch (publicKey alone OR publicKeyId alone) is rejected with `.keyChanged`,
            // and same-key reconnect (new connectionEpoch) is rejected with `.sessionChanged` (Review #2).
            let liveDifferentKey = LiveEgressClientState.connected(
                partnerPublicKey: "legacy-pub-other",
                partnerPublicKeyId: "legacy-kid-1",
                supportsEgressClient: true,
                connectionEpoch: epoch1
            )
            let liveDifferentKeyID = LiveEgressClientState.connected(
                partnerPublicKey: "legacy-pub-1",
                partnerPublicKeyId: "legacy-kid-other",
                supportsEgressClient: true,
                connectionEpoch: epoch1
            )
            let liveReconnectedSameKey = LiveEgressClientState.connected(
                partnerPublicKey: "legacy-pub-1",
                partnerPublicKeyId: "legacy-kid-1",
                supportsEgressClient: true,
                connectionEpoch: epoch2
            )
            #expect(macLegacy.canConfirmLegacyEgressUpgrade(liveState: liveDifferentKey) == false)
            #expect(macLegacy.canConfirmLegacyEgressUpgrade(liveState: liveDifferentKeyID) == false)
            #expect(settings.confirmLegacyPairingAndAuthorizeEgress(initialRequest, liveState: liveDifferentKey) == .rejected(.keyChanged))
            #expect(settings.confirmLegacyPairingAndAuthorizeEgress(initialRequest, liveState: liveDifferentKeyID) == .rejected(.keyChanged))
            #expect(settings.confirmLegacyPairingAndAuthorizeEgress(initialRequest, liveState: liveReconnectedSameKey) == .rejected(.sessionChanged))
            #expect(settings.getPairing(id: "pair-legacy-json")?.legacyPairingConfirmation == nil)
            #expect(settings.getPairing(id: "pair-legacy-json")?.egressAuthorization == nil)

            // Valid live Mac handshake matching snapshot -> succeeds atomically and preserves `pairingOrigin == nil`.
            #expect(macLegacy.canConfirmLegacyEgressUpgrade(liveState: liveKey1Mac) == true)
            let capturedReq = try #require(LegacyPairingConfirmationRequest(viewer: macLegacy, liveState: liveKey1Mac))
            #expect(settings.confirmLegacyPairingAndAuthorizeEgress(capturedReq, liveState: liveKey1Mac) == .authorized)
            let confirmed = try #require(settings.getPairing(id: "pair-legacy-json"))
            #expect(confirmed.pairingOrigin == nil)
            #expect(confirmed.isLegacyPairingConfirmed == true)
            #expect(confirmed.isEligibleForEgressAuthorization == true)
            #expect(confirmed.isEgressAuthorized == true)
            #expect(confirmed.canConfirmLegacyEgressUpgrade(liveState: liveKey1Mac) == false)

            // Persistence round-trip via a fresh AppSettings instance retains confirmation & authorization.
            let reloadedSettings = AppSettings()
            let reloaded = try #require(reloadedSettings.getPairing(id: "pair-legacy-json"))
            #expect(reloaded.pairingOrigin == nil)
            #expect(reloaded.isLegacyPairingConfirmed == true)
            #expect(reloaded.isEligibleForEgressAuthorization == true)
            #expect(reloaded.isEgressAuthorized == true)

            // Revoke clears egressAuthorization while preserving legacyPairingConfirmation;
            // re-enabling same key succeeds directly WITHOUT re-confirmation (User Ruling A1).
            #expect(settings.setViewerEgressAuthorized(false, for: "pair-legacy-json") == true)
            let afterRevoke = try #require(settings.getPairing(id: "pair-legacy-json"))
            #expect(afterRevoke.isEgressAuthorized == false)
            #expect(afterRevoke.egressAuthorization == nil)
            #expect(afterRevoke.isLegacyPairingConfirmed == true)
            #expect(afterRevoke.isEligibleForEgressAuthorization == true)
            #expect(afterRevoke.canConfirmLegacyEgressUpgrade(liveState: liveKey1Mac) == false)
            #expect(settings.setViewerEgressAuthorized(true, for: "pair-legacy-json") == true)
            #expect(settings.getPairing(id: "pair-legacy-json")?.isEgressAuthorized == true)

            // Same-key refresh retains confirmation, authorization, and capability.
            pairingManager.updatePartnerPublicKey(deviceId: "pair-legacy-json", publicKey: "legacy-pub-1", publicKeyId: "legacy-kid-1")
            let afterSameKey = try #require(settings.getPairing(id: "pair-legacy-json"))
            #expect(afterSameKey.isLegacyPairingConfirmed == true)
            #expect(afterSameKey.isEgressAuthorized == true)
            #expect(afterSameKey.supportsEgressClient == true)

            // Rotating `partnerPublicKeyId` alone invalidates confirmation, authorization, and capability!
            pairingManager.updatePartnerPublicKey(deviceId: "pair-legacy-json", publicKey: "legacy-pub-1", publicKeyId: "legacy-kid-2")
            let afterKeyIDRotate = try #require(settings.getPairing(id: "pair-legacy-json"))
            #expect(afterKeyIDRotate.legacyPairingConfirmation == nil)
            #expect(afterKeyIDRotate.egressAuthorization == nil)
            #expect(afterKeyIDRotate.supportsEgressClient == nil)
            #expect(afterKeyIDRotate.isLegacyPairingConfirmed == false)
            #expect(afterKeyIDRotate.isEgressAuthorized == false)
            #expect(settings.setViewerEgressAuthorized(true, for: "pair-legacy-json") == false)

            // Dialog race: even after new key completes a Mac handshake, submitting the OLD snapshot fails with `.keyChanged`!
            settings.recordEgressClientCapability(true, pairID: "pair-legacy-json", publicKey: "legacy-pub-1", keyID: "legacy-kid-2")
            let liveKeyID2 = LiveEgressClientState.connected(
                partnerPublicKey: "legacy-pub-1",
                partnerPublicKeyId: "legacy-kid-2",
                supportsEgressClient: true,
                connectionEpoch: epoch2
            )
            #expect(settings.confirmLegacyPairingAndAuthorizeEgress(initialRequest, liveState: liveKeyID2) == .rejected(.keyChanged))
            #expect(settings.getPairing(id: "pair-legacy-json")?.isLegacyPairingConfirmed == false)

            // Confirm on new keyID, then rotate `partnerPublicKey` alone -> invalidates all three again!
            let keyID2Viewer = try #require(settings.getPairing(id: "pair-legacy-json"))
            let reqKeyID2 = try #require(LegacyPairingConfirmationRequest(viewer: keyID2Viewer, liveState: liveKeyID2))
            #expect(settings.confirmLegacyPairingAndAuthorizeEgress(reqKeyID2, liveState: liveKeyID2) == .authorized)
            #expect(settings.getPairing(id: "pair-legacy-json")?.isEgressAuthorized == true)

            pairingManager.updatePartnerPublicKey(deviceId: "pair-legacy-json", publicKey: "legacy-pub-2", publicKeyId: "legacy-kid-2")
            let afterPubRotate = try #require(settings.getPairing(id: "pair-legacy-json"))
            #expect(afterPubRotate.legacyPairingConfirmation == nil)
            #expect(afterPubRotate.egressAuthorization == nil)
            #expect(afterPubRotate.supportsEgressClient == nil)
            #expect(afterPubRotate.isLegacyPairingConfirmed == false)
            #expect(afterPubRotate.isEgressAuthorized == false)

            // Dialog race on unpair: submitting a captured snapshot after removal fails with `.pairingNotFound`.
            let staleUnpairReq = LegacyPairingConfirmationRequest(
                viewerID: afterPubRotate.id,
                displayName: afterPubRotate.displayName,
                pairedAt: afterPubRotate.pairedAt,
                partnerPublicKey: afterPubRotate.partnerPublicKey,
                partnerPublicKeyId: afterPubRotate.partnerPublicKeyId,
                connectionEpoch: epoch2
            )
            settings.removePairing(id: "pair-legacy-json")
            #expect(settings.confirmLegacyPairingAndAuthorizeEgress(staleUnpairReq, liveState: liveKeyID2) == .rejected(.pairingNotFound))
        }
    }

    @Test("Legacy pairing real Relay v2 WebSocket upgrade via AppCoordinator pushes live authorization for HTTP & SOCKS5 without reconnecting")
    @MainActor
    func legacyPairingLiveWebSocketUpgradeEnablesDualProtocolWithoutReconnect() async throws {
        VersionOverrideLease.acquire("3.1.61")
        defer { VersionOverrideLease.release() }

        let inMemorySecrets = SecretsService.inMemory()
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = inMemorySecrets
            $0[RelayCredentials.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[DeviceNameClient.self] = DeviceNameClient(current: { "Gateway Mac" })
        } operation: {
            let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.legacyws")
            let echoServer = try await LoopbackEchoServer.start()
            defer { Task { await echoServer.stop() } }

            let relayV2 = try await LoopbackRelayBridge.start(advertiseTransportV2: true)
            defer { relayV2.stop() }

            let viewerConnectionManager = try await ViewerConnectionManager()
            let viewerKey = try #require(try inMemorySecrets.loadKeyPair())
            let hostKey = StoredKeyPair.generateNew()
            let hostE2EE = E2EEService(keyPair: hostKey)

            let coordinator = AppCoordinator()
            let settings = coordinator.settings
            let wsURL = try #require(URL(string: "ws://127.0.0.1:\(relayV2.port)"))
            settings.externalServerURL = wsURL.absoluteString

            let pairID = "ws-legacy-upgrade-pair"
            let offlinePairID = "ws-legacy-offline-pair"
            settings.addPairing(PairedViewer(
                id: pairID,
                deviceName: "Legacy Compute Mac",
                partnerPublicKey: viewerKey.publicKeyData.base64EncodedString(),
                partnerPublicKeyId: viewerKey.keyId,
                supportsEgressClient: nil,
                pairingOrigin: nil
            ))
            // Second legacy viewer that previously completed a Mac handshake (`supportsEgressClient == true`)
            // but is currently offline -> must be rejected by AppCoordinator (Review #1).
            settings.addPairing(PairedViewer(
                id: offlinePairID,
                deviceName: "Offline Legacy Mac",
                partnerPublicKey: "offline-pub",
                partnerPublicKeyId: "offline-kid",
                supportsEgressClient: true,
                pairingOrigin: nil
            ))

            let hostPairing = PairedHost(
                id: pairID,
                hostName: "Gateway Mac",
                username: "tester",
                partnerPublicKey: hostKey.publicKeyData.base64EncodedString(),
                partnerPublicKeyId: hostKey.keyId
            )
            settings.addHostPairing(hostPairing)

            let gateway = HostEgressGateway(
                policy: EgressGatewayPolicy(upstreamMode: .direct),
                dnsResolver: { _, _ in .success(["142.250.190.46"]) },
                dialer: { _ in
                    try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
                }
            )
            defer { Task { await gateway.shutdownAll() } }

            let tmux = TmuxService(tmuxPath: "/must/not/run")
            let controls = TmuxControlClientManager(tmuxPath: "/must/not/run")
            let panes = PaneStreamManager(tmuxService: tmux, controlClientManager: controls)
            let connectedViewerManager = ConnectedViewerManager(
                settings: settings,
                e2eeService: hostE2EE,
                keyPair: hostKey
            )
            let streams = TerminalStreamService(streamSender: connectedViewerManager.terminalConnections, paneStreamManager: panes)
            connectedViewerManager.configureTerminalRuntime(streams, executor: TmuxCommandExecutor(tmuxService: tmux))
            connectedViewerManager.configureEgressGateway(gateway)
            coordinator.connectedViewerManager = connectedViewerManager

            let localProxyManager = LocalEgressProxyManager()
            localProxyManager.configure(settings: settings, viewerConnectionManager: viewerConnectionManager, onActivePortsChanged: { _ in })
            viewerConnectionManager.onEgressTunnelMessage = { hostID, message, epoch in
                localProxyManager.handleInboundTunnelMessage(hostID: hostID, message: message, epoch: epoch)
            }
            viewerConnectionManager.onEgressSessionReset = { hostID, newEpoch in
                localProxyManager.handleRemoteSessionReset(hostID: hostID, newEpoch: newEpoch)
            }
            viewerConnectionManager.onEgressAuthorizationChanged = { hostID, authorized in
                localProxyManager.handleAuthorizationChanged(hostID: hostID, authorized: authorized)
            }

            let portProbe = LocalEgressProxy(hostID: "probe-legacy-ws", port: 0, password: "p")
            let localPort = try await portProbe.start()
            await portProbe.stop()
            settings.setLocalEgressProxyConfig(LocalEgressProxyConfig(enabled: true, port: localPort), for: pairID)
            await localProxyManager.reconcileAll()
            let localPassword = try #require(try await inMemorySecrets.loadSecret(LocalEgressProxyManager.keychainAccount(for: pairID)))

            defer {
                Task {
                    await localProxyManager.stopAll()
                    await connectedViewerManager.disconnectAll()
                    await viewerConnectionManager.disconnect(from: pairID)
                }
            }

            // Connect ONLY the online legacy pairing (leave `offlinePairID` disconnected).
            let onlineViewerRecord = try #require(settings.getPairing(id: pairID))
            await connectedViewerManager.connect(to: onlineViewerRecord)
            await viewerConnectionManager.connect(
                to: hostPairing,
                serverURL: wsURL,
                deviceId: "legacy-viewer-dev",
                deviceName: "Legacy Compute Mac"
            )
            let viewerClient = try #require(viewerConnectionManager.connection(for: pairID)?.relayClient)

            // Wait for live Relay v2 + CXP3 + Mac peerHello handshake (still unauthorized!).
            for _ in 0..<200 {
                let hostConn = connectedViewerManager.connection(for: pairID)
                if
                    hostConn?.canUseEgressTunnelTransport == true,
                    viewerClient.canUseEgressTunnelTransport,
                    settings.getPairing(id: pairID)?.supportsEgressClient == true {
                    break
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            let hostConn = try #require(connectedViewerManager.connection(for: pairID))
            #expect(hostConn.canUseEgressTunnelTransport == true)
            #expect(viewerClient.canUseEgressTunnelTransport == true)
            #expect(viewerClient.hostEgressAuthorized == false)
            #expect(settings.getPairing(id: pairID)?.supportsEgressClient == true)
            #expect(settings.getPairing(id: pairID)?.isEgressAuthorized == false)

            // 1. Before confirmation: direct authorize fails, offline viewer fails, stale key fails,
            // and BOTH HTTP CONNECT (503) and SOCKS5 (0x04) fail closed!
            #expect(await coordinator.setViewerEgressAuthorized(true, for: pairID) == false)

            let offlineViewer = try #require(settings.getPairing(id: offlinePairID))
            let offlineReq = LegacyPairingConfirmationRequest(
                viewerID: offlineViewer.id,
                displayName: offlineViewer.displayName,
                pairedAt: offlineViewer.pairedAt,
                partnerPublicKey: offlineViewer.partnerPublicKey,
                partnerPublicKeyId: offlineViewer.partnerPublicKeyId,
                connectionEpoch: UUID()
            )
            #expect(await coordinator.confirmLegacyViewerEgressAuthorization(offlineReq) == .rejected(.peerNotConnected))
            #expect(settings.getPairing(id: offlinePairID)?.legacyPairingConfirmation == nil)
            #expect(settings.getPairing(id: offlinePairID)?.egressAuthorization == nil)

            let currentLegacy = try #require(settings.getPairing(id: pairID))
            let initialSessionSnapshot = try #require(LegacyPairingConfirmationRequest(viewer: currentLegacy, liveState: hostConn.liveEgressClientState))
            let staleSnapshot = LegacyPairingConfirmationRequest(
                viewerID: currentLegacy.id,
                displayName: currentLegacy.displayName,
                pairedAt: currentLegacy.pairedAt,
                partnerPublicKey: currentLegacy.partnerPublicKey,
                partnerPublicKeyId: "stale-key-id",
                connectionEpoch: initialSessionSnapshot.connectionEpoch
            )
            #expect(await coordinator.confirmLegacyViewerEgressAuthorization(staleSnapshot) == .rejected(.keyChanged))
            #expect(settings.getPairing(id: pairID)?.isEgressAuthorized == false)

            let preHTTP = try await rawHTTPConnect(port: localPort, target: "api.openai.com:443", auth: "ctrlx:\(localPassword)", queue: testQueue)
            #expect(preHTTP.statusLine.contains("503"))
            let preSOCKS = try await rawSOCKS5Connect(port: localPort, host: "chatgpt.com", targetPort: 443, username: "ctrlx", password: localPassword, queue: testQueue)
            preSOCKS.connection.cancel()
            #expect(preSOCKS.replyCode == 0x04)

            // 1b. Review #2: Disconnect and reconnect with the SAME public key -> submitting the old
            // dialog snapshot MUST be rejected with `.sessionChanged` and persist nothing!
            await viewerConnectionManager.disconnect(from: pairID)
            for _ in 0..<150 where hostConn.liveEgressClientState != .disconnected {
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(hostConn.liveEgressClientState == .disconnected)
            #expect(await coordinator.confirmLegacyViewerEgressAuthorization(initialSessionSnapshot) == .rejected(.peerNotConnected))

            await viewerConnectionManager.connect(
                to: hostPairing,
                serverURL: wsURL,
                deviceId: "legacy-viewer-dev",
                deviceName: "Legacy Compute Mac"
            )
            let reconnectedClient = try #require(viewerConnectionManager.connection(for: pairID)?.relayClient)
            for _ in 0..<200 {
                if
                    hostConn.canUseEgressTunnelTransport,
                    reconnectedClient.canUseEgressTunnelTransport,
                    case let .connected(_, _, true, newEpoch) = hostConn.liveEgressClientState,
                    newEpoch != initialSessionSnapshot.connectionEpoch {
                    break
                }
                try? await Task.sleep(for: .milliseconds(15))
            }
            guard case let .connected(_, _, true, reconnectedHostEpoch) = hostConn.liveEgressClientState else {
                Issue.record("Expected live connected state after same-key reconnect")
                return
            }
            #expect(reconnectedHostEpoch != initialSessionSnapshot.connectionEpoch)
            #expect(await coordinator.confirmLegacyViewerEgressAuthorization(initialSessionSnapshot) == .rejected(.sessionChanged))
            #expect(settings.getPairing(id: pairID)?.legacyPairingConfirmation == nil)
            #expect(settings.getPairing(id: pairID)?.egressAuthorization == nil)

            // 2. Confirm legacy pairing with the current session snapshot via production AppCoordinator:
            // live `.policyUpdate(authorized: true)` enables HTTP CONNECT & SOCKS5 without reconnecting!
            let epochBeforeConfirm = reconnectedClient.currentHostConnectionEpoch
            let refreshedLegacy = try #require(settings.getPairing(id: pairID))
            let validSnapshot = try #require(LegacyPairingConfirmationRequest(viewer: refreshedLegacy, liveState: hostConn.liveEgressClientState))
            #expect(await coordinator.confirmLegacyViewerEgressAuthorization(validSnapshot) == .authorized)
            #expect(settings.getPairing(id: pairID)?.pairingOrigin == nil)
            #expect(settings.getPairing(id: pairID)?.isLegacyPairingConfirmed == true)
            #expect(settings.getPairing(id: pairID)?.isEgressAuthorized == true)

            for _ in 0..<150 {
                let diag = await localProxyManager.proxyDiagnostics(for: pairID)
                if reconnectedClient.hostEgressAuthorized, diag?.isAuthorized == true {
                    break
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(reconnectedClient.currentHostConnectionEpoch == epochBeforeConfirm)
            #expect(reconnectedClient.hostEgressAuthorized == true)
            #expect(await localProxyManager.proxyDiagnostics(for: pairID)?.isAuthorized == true)

            let httpPayload = Data("legacy-upgrade-http-payload".utf8)
            #expect(try await httpConnectEcho(port: localPort, target: "api.openai.com:443", auth: "ctrlx:\(localPassword)", payload: httpPayload, queue: testQueue) == httpPayload)
            let socksPayload = Data("legacy-upgrade-socks5-payload".utf8)
            #expect(try await socks5Echo(port: localPort, host: "chatgpt.com", targetPort: 443, username: "ctrlx", password: localPassword, payload: socksPayload, queue: testQueue) == socksPayload)

            // 3. Revoke live -> immediately fails closed while keeping confirmation; re-enable without re-confirmation works!
            #expect(await coordinator.setViewerEgressAuthorized(false, for: pairID) == true)
            for _ in 0..<150 {
                let diag = await localProxyManager.proxyDiagnostics(for: pairID)
                if !reconnectedClient.hostEgressAuthorized, diag?.isAuthorized == false {
                    break
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            let revokedHTTP = try await rawHTTPConnect(port: localPort, target: "api.openai.com:443", auth: "ctrlx:\(localPassword)", queue: testQueue)
            #expect(revokedHTTP.statusLine.contains("503"))
            #expect(settings.getPairing(id: pairID)?.isLegacyPairingConfirmed == true)

            #expect(await coordinator.setViewerEgressAuthorized(true, for: pairID) == true)
            for _ in 0..<150 {
                let diag = await localProxyManager.proxyDiagnostics(for: pairID)
                if reconnectedClient.hostEgressAuthorized, diag?.isAuthorized == true {
                    break
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(reconnectedClient.currentHostConnectionEpoch == epochBeforeConfirm)
            let reenabledPayload = Data("legacy-reenabled-no-reconfirm".utf8)
            #expect(try await httpConnectEcho(port: localPort, target: "api.openai.com:443", auth: "ctrlx:\(localPassword)", payload: reenabledPayload, queue: testQueue) == reenabledPayload)
        }
    }

    @Test("Review #1: Initial legacy confirmation is rejected immediately during 300 ms slow terminal disconnect cleanup before ConnectedViewer receives disconnect")
    @MainActor
    func legacyPairingConfirmationRejectedDuringSlowTerminalDisconnectCleanup() async throws {
        VersionOverrideLease.acquire("3.1.61")
        defer { VersionOverrideLease.release() }

        let inMemorySecrets = SecretsService.inMemory()
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = inMemorySecrets
            $0[RelayCredentials.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[DeviceNameClient.self] = DeviceNameClient(current: { "Gateway Mac" })
        } operation: {
            let relay = try await LoopbackRelayBridge.start(advertiseTransportV2: true)
            defer { relay.stop() }

            let viewerConnectionManager = try await ViewerConnectionManager()
            let viewerKey = try #require(try inMemorySecrets.loadKeyPair())
            let hostKey = StoredKeyPair.generateNew()
            let hostE2EE = E2EEService(keyPair: hostKey)

            let coordinator = AppCoordinator()
            let settings = coordinator.settings
            let wsURL = try #require(URL(string: "ws://127.0.0.1:\(relay.port)"))
            settings.externalServerURL = wsURL.absoluteString

            let pairID = "ws-legacy-slow-disconnect"
            settings.addPairing(PairedViewer(
                id: pairID,
                deviceName: "Legacy Slow Disconnect Mac",
                partnerPublicKey: viewerKey.publicKeyData.base64EncodedString(),
                partnerPublicKeyId: viewerKey.keyId,
                supportsEgressClient: nil,
                pairingOrigin: nil
            ))
            let hostPairing = PairedHost(
                id: pairID,
                hostName: "Gateway Mac",
                username: "tester",
                partnerPublicKey: hostKey.publicKeyData.base64EncodedString(),
                partnerPublicKeyId: hostKey.keyId
            )
            settings.addHostPairing(hostPairing)

            let gateway = HostEgressGateway(
                policy: EgressGatewayPolicy(upstreamMode: .direct),
                dnsResolver: { _, _ in .success(["142.250.190.46"]) }
            )
            defer { Task { await gateway.shutdownAll() } }

            // Stall terminal stream stop for 300 ms so `HostTerminalConnection.suspendTerminal()`
            // resets the egress gateway and rotates epoch well BEFORE `.viewerDisconnected` is
            // forwarded to `ConnectedViewer` on MainActor.
            let slowStopSender = SlowStopTerminalStreamSender(streamEndDelay: .milliseconds(300))
            let streams = await Task { @TerminalIOActor in
                let paneContext = StreamContext(paneId: "%98", viewerId: pairID)
                paneContext.finishBootstrap(for: pairID)
                return TerminalStreamService(streamSender: slowStopSender, activeStreams: ["%98": paneContext])
            }.value
            let tmux = TmuxService(tmuxPath: "/must/not/run")

            let connectedViewerManager = ConnectedViewerManager(
                settings: settings,
                e2eeService: hostE2EE,
                keyPair: hostKey
            )
            connectedViewerManager.configureTerminalRuntime(streams, executor: TmuxCommandExecutor(tmuxService: tmux))
            connectedViewerManager.configureEgressGateway(gateway)
            coordinator.connectedViewerManager = connectedViewerManager

            defer {
                Task {
                    await connectedViewerManager.disconnectAll()
                    await viewerConnectionManager.disconnect(from: pairID)
                }
            }

            let viewerRecord = try #require(settings.getPairing(id: pairID))
            await connectedViewerManager.connect(to: viewerRecord)
            await viewerConnectionManager.connect(
                to: hostPairing,
                serverURL: wsURL,
                deviceId: "legacy-slow-viewer",
                deviceName: "Legacy Slow Disconnect Mac"
            )

            for _ in 0..<200 {
                let hostConn = connectedViewerManager.connection(for: pairID)
                let diag = await gateway.diagnostics(for: pairID)
                if
                    hostConn?.canUseEgressTunnelTransport == true,
                    settings.getPairing(id: pairID)?.supportsEgressClient == true,
                    diag != nil {
                    break
                }
                try? await Task.sleep(for: .milliseconds(15))
            }
            let hostConn = try #require(connectedViewerManager.connection(for: pairID))
            let liveViewer = try #require(settings.getPairing(id: pairID))
            #expect(await gateway.diagnostics(for: pairID) != nil)
            let dialogSnapshot = try #require(LegacyPairingConfirmationRequest(viewer: liveViewer, liveState: hostConn.liveEgressClientState))

            // Trigger disconnect and wait for `HostTerminalConnection.suspendTerminal()` to reset
            // the gateway WHILE the 300 ms terminal stop is still blocking `.viewerDisconnected` UI delivery!
            await viewerConnectionManager.disconnect(from: pairID)
            for _ in 0..<150 where await gateway.diagnostics(for: pairID) != nil {
                try? await Task.sleep(for: .milliseconds(2))
            }
            #expect(await gateway.diagnostics(for: pairID) == nil)
            #expect(slowStopSender.didFinishStop == false)
            #expect(hostConn.isViewerConnected == true)

            // Confirming during this slow-cleanup window MUST be rejected immediately with zero persisted state!
            let result = await coordinator.confirmLegacyViewerEgressAuthorization(dialogSnapshot)
            #expect(result == .rejected(.peerNotConnected))
            #expect(settings.getPairing(id: pairID)?.legacyPairingConfirmation == nil)
            #expect(settings.getPairing(id: pairID)?.egressAuthorization == nil)
            #expect(settings.getPairing(id: pairID)?.isLegacyPairingConfirmed == false)
            #expect(settings.getPairing(id: pairID)?.isEgressAuthorized == false)

            // Confirm the 300 ms terminal cleanup completes afterwards and marks ConnectedViewer disconnected.
            for _ in 0..<100 where !slowStopSender.didFinishStop || hostConn.liveEgressClientState != .disconnected {
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(slowStopSender.didFinishStop == true)
            #expect(hostConn.liveEgressClientState == .disconnected)
        }
    }

    @Test("Explicit upstream proxy URL parser rejects embedded credentials, queries, fragments, and non-root paths")
    func upstreamProxyURLParserRejectsCredentials() {
        #expect(EgressUpstreamEndpoint.parse("http://127.0.0.1:6152") == EgressUpstreamEndpoint(scheme: .http, host: "127.0.0.1", port: 6_152))
        #expect(EgressUpstreamEndpoint.parse("socks5://127.0.0.1:6153") == EgressUpstreamEndpoint(scheme: .socks5, host: "127.0.0.1", port: 6_153))
        #expect(EgressUpstreamEndpoint.parse("http://user:secret@127.0.0.1:6152") == nil)
        #expect(EgressUpstreamEndpoint.parse("socks5://token@127.0.0.1:6153") == nil)
        #expect(EgressUpstreamEndpoint.parse("http://127.0.0.1:6152/path") == nil)
        #expect(EgressUpstreamEndpoint.parse("http://127.0.0.1:6152?a=1") == nil)
        #expect(EgressUpstreamEndpoint.parse("http://127.0.0.1:6152#frag") == nil)
    }

    // MARK: - Domain Policy, SSRF, Fake-IP, and System Proxy Resolution

    @Test("Domain validator enforces allowlist, port 443, anti-loop, and rejects raw IPs & local names")
    func domainValidationAndAntiLoop() {
        var policy = EgressGatewayPolicy(customAllowedDomains: ["*.custom-ai.example.com"])
        let relayHosts: Set = ["relay.ctrlx.example.com"]

        // Built-in LLM and HTTPS 204 health-check domains pass.
        for allowed in ["chatgpt.com", "api.openai.com", "cloudcode-pa.googleapis.com", "www.googleapis.com", "www.gstatic.com", "api.anthropic.com", "claude.ai", "v1.custom-ai.example.com"] {
            let result = EgressDomainValidator.validateTarget(host: allowed, port: 443, policy: policy, selfRelayHosts: relayHosts)
            #expect((try? result.get().host) == allowed)
        }

        // Non-allowlisted domain rejected when allowAllPublicDomains is false.
        #expect(rejectReason(of: EgressDomainValidator.validateTarget(host: "example.org", port: 443, policy: policy, selfRelayHosts: relayHosts)) == .domainNotAllowed)

        // Port != 443 always rejected.
        #expect(rejectReason(of: EgressDomainValidator.validateTarget(host: "chatgpt.com", port: 80, policy: policy, selfRelayHosts: relayHosts)) == .portNotAllowed)

        // Self Relay host always blocked to prevent loops.
        policy.allowAllPublicDomains = true
        #expect(rejectReason(of: EgressDomainValidator.validateTarget(host: "relay.ctrlx.example.com", port: 443, policy: policy, selfRelayHosts: relayHosts)) == .loopBlocked)

        // Raw IP literals (IPv4, hex IPv4, IPv6) and local hostnames are ALWAYS blocked even with allowAllPublicDomains = true.
        for blocked in ["1.1.1.1", "127.0.0.1", "0x7f000001", "2130706433", "[::1]", "localhost", "mac-mini.local", "printer.lan", "intranet"] {
            let res = EgressDomainValidator.validateTarget(host: blocked, port: 443, policy: policy, selfRelayHosts: relayHosts)
            switch res {
            case .failure(.ssrfBlocked),
                 .failure(.domainNotAllowed):
                break
            default:
                Issue.record("Expected \(blocked) to be rejected, got \(res)")
            }
        }

        // Legitimate public domain passes when allowAllPublicDomains = true (flagged as not in allowlist).
        let publicRes = EgressDomainValidator.validateTarget(host: "example.org", port: 443, policy: policy, selfRelayHosts: relayHosts)
        #expect((try? publicRes.get().matchedAllowlist) == false)
    }

    @Test("IP validator blocks private, loopback, link-local, CGNAT, ULA, NAT64, and Surge Fake-IP 198.18.0.0/15")
    func ipValidatorBlocksSSRFAndFakeIP() {
        let blocked = [
            "0.0.0.0",
            "10.0.0.1",
            "100.64.0.1",
            "127.0.0.1",
            "169.254.169.254",
            "172.16.0.1",
            "192.168.1.1",
            "198.18.0.1", // Surge Enhanced Mode Fake-IP
            "198.19.255.254", // Upper end of 198.18.0.0/15
            "224.0.0.1",
            "255.255.255.255",
            "::1",
            "::",
            "fe80::1",
            "fc00::1",
            "fd12:3456::1",
            "::ffff:127.0.0.1",
            "::ffff:198.18.0.2",
            "64:ff9b::10.0.0.1",
            "2001:db8::1",
        ]
        for ip in blocked {
            #expect(EgressIPValidator.isPublicRoutableIPString(ip) == false, "Expected \(ip) to be rejected")
        }

        let allowed = [
            "142.250.190.46",
            "104.18.32.47",
            "1.1.1.1",
            "2606:4700:4700::1111",
            "2607:f8b0:4005:80b::200e",
        ]
        for ip in allowed {
            #expect(EgressIPValidator.isPublicRoutableIPString(ip) == true, "Expected \(ip) to be allowed")
        }
    }

    @Test("System proxy resolver handles HTTPS, SOCKS, direct, fails closed on PAC, and blocks local self-loop")
    func systemProxyResolverBehavior() {
        let httpsEntry: [[String: Any]] = [[
            kCFProxyTypeKey as String: kCFProxyTypeHTTPS as String,
            kCFProxyHostNameKey as String: "127.0.0.1",
            kCFProxyPortNumberKey as String: NSNumber(value: 6_152),
        ]]
        #expect(
            EgressSystemProxyResolver.resolveProxyEntries(httpsEntry, localEgressPorts: [17_891])
                == .upstreamProxy(EgressUpstreamEndpoint(scheme: .http, host: "127.0.0.1", port: 6_152))
        )

        // Self-loop to our own LocalEgressProxy listening port must be blocked.
        let selfLoopEntry: [[String: Any]] = [[
            kCFProxyTypeKey as String: kCFProxyTypeHTTPS as String,
            kCFProxyHostNameKey as String: "127.0.0.1",
            kCFProxyPortNumberKey as String: NSNumber(value: 17_891),
        ]]
        #expect(
            EgressSystemProxyResolver.resolveProxyEntries(selfLoopEntry, localEgressPorts: [17_891])
                == .rejected(.loopBlocked)
        )

        // SOCKS5 system proxy resolves cleanly.
        let socksEntry: [[String: Any]] = [[
            kCFProxyTypeKey as String: kCFProxyTypeSOCKS as String,
            kCFProxyHostNameKey as String: "127.0.0.1",
            kCFProxyPortNumberKey as String: NSNumber(value: 6_153),
        ]]
        #expect(
            EgressSystemProxyResolver.resolveProxyEntries(socksEntry, localEgressPorts: [])
                == .upstreamProxy(EgressUpstreamEndpoint(scheme: .socks5, host: "127.0.0.1", port: 6_153))
        )

        // Unsupported PAC must fail closed rather than silently falling back to direct.
        let pacEntry: [[String: Any]] = [[
            kCFProxyTypeKey as String: kCFProxyTypeAutoConfigurationURL as String,
        ]]
        #expect(
            EgressSystemProxyResolver.resolveProxyEntries(pacEntry, localEgressPorts: [])
                == .rejected(.pacUnsupported)
        )

        // Prioritized [PAC, DIRECT] list MUST NOT fall through to trailing DIRECT (Review #6).
        let pacThenDirect: [[String: Any]] = [
            [kCFProxyTypeKey as String: kCFProxyTypeAutoConfigurationURL as String],
            [kCFProxyTypeKey as String: kCFProxyTypeNone as String],
        ]
        #expect(
            EgressSystemProxyResolver.resolveProxyEntries(pacThenDirect, localEgressPorts: [])
                == .rejected(.pacUnsupported)
        )

        // Prioritized [HTTPS, PAC] uses the first valid HTTPS proxy.
        let httpsThenPAC: [[String: Any]] = [
            [
                kCFProxyTypeKey as String: kCFProxyTypeHTTPS as String,
                kCFProxyHostNameKey as String: "127.0.0.1",
                kCFProxyPortNumberKey as String: NSNumber(value: 6_152),
            ],
            [kCFProxyTypeKey as String: kCFProxyTypeAutoConfigurationURL as String],
        ]
        #expect(
            EgressSystemProxyResolver.resolveProxyEntries(httpsThenPAC, localEgressPorts: [])
                == .upstreamProxy(EgressUpstreamEndpoint(scheme: .http, host: "127.0.0.1", port: 6_152))
        )

        // Empty or malformed proxy entries fail closed instead of silently going direct.
        #expect(EgressSystemProxyResolver.resolveProxyEntries([], localEgressPorts: []) == .rejected(.dialFailed))
        let malformedHTTPS: [[String: Any]] = [
            [kCFProxyTypeKey as String: kCFProxyTypeHTTPS as String],
            [kCFProxyTypeKey as String: kCFProxyTypeNone as String],
        ]
        #expect(EgressSystemProxyResolver.resolveProxyEntries(malformedHTTPS, localEgressPorts: []) == .rejected(.dialFailed))

        // Explicit Direct entry (system proxy off or ExceptionsList hit) resolves cleanly.
        let directEntry: [[String: Any]] = [[
            kCFProxyTypeKey as String: kCFProxyTypeNone as String,
        ]]
        #expect(
            EgressSystemProxyResolver.resolveProxyEntries(directEntry, localEgressPorts: [])
                == .direct
        )
    }

    // MARK: - HostEgressGateway Upstream Trust, Dial/Revocation Race & Repeated Handshake

    @Test("Allow-all-domains through an upstream proxy requires explicit trust bound to exact upstream fingerprint")
    func explicitUpstreamTrustRequirement() async {
        let upstreamA = EgressUpstreamEndpoint(scheme: .http, host: "127.0.0.1", port: 6_152)
        let upstreamB = EgressUpstreamEndpoint(scheme: .http, host: "127.0.0.1", port: 7_890)

        let collector = MessageCollector()
        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(
                allowAllPublicDomains: true,
                upstreamMode: .explicitProxy,
                explicitUpstreamProxyURL: upstreamA.fingerprint,
                trustedUpstreamFingerprint: nil
            ),
            routeResolver: { _, _, policy, _ in
                guard let ep = policy.parsedExplicitUpstream else { return .rejected(.dialFailed) }
                return .upstreamProxy(ep)
            },
            dialer: { _ in MockEchoStream() }
        )
        let epoch = UUID()
        let channel = await gateway.attachViewer(viewerID: "v1", epoch: epoch, authorized: true) { msg, _ in
            collector.append(msg)
            return true
        }

        // 1. Non-allowlist domain through untrusted upstream MUST be rejected with `.upstreamUntrusted`.
        #expect(channel.enqueue(EgressTunnelMessage(.open(streamID: 1, host: "custom-site.example.org", port: 443, initialWindowBytes: 65_536))))
        let ack1 = await collector.waitForOpenAck(streamID: 1)
        #expect(ack1?.accepted == false)
        #expect(ack1?.rejectReason == .upstreamUntrusted)

        // 2. Built-in allowlist domain still succeeds without upstream-all-domain trust.
        #expect(channel.enqueue(EgressTunnelMessage(.open(streamID: 2, host: "api.openai.com", port: 443, initialWindowBytes: 65_536))))
        let ack2 = await collector.waitForOpenAck(streamID: 2)
        #expect(ack2?.accepted == true)

        // 3. Trusting upstreamA allows non-allowlist domain.
        await gateway.updatePolicy(EgressGatewayPolicy(
            allowAllPublicDomains: true,
            upstreamMode: .explicitProxy,
            explicitUpstreamProxyURL: upstreamA.fingerprint,
            trustedUpstreamFingerprint: upstreamA.fingerprint
        ))
        #expect(channel.enqueue(EgressTunnelMessage(.open(streamID: 3, host: "custom-site.example.org", port: 443, initialWindowBytes: 65_536))))
        let ack3 = await collector.waitForOpenAck(streamID: 3)
        #expect(ack3?.accepted == true)

        // 4. Changing upstream to upstreamB invalidates prior trust for upstreamA -> rejected again.
        await gateway.updatePolicy(EgressGatewayPolicy(
            allowAllPublicDomains: true,
            upstreamMode: .explicitProxy,
            explicitUpstreamProxyURL: upstreamB.fingerprint,
            trustedUpstreamFingerprint: upstreamA.fingerprint
        ))
        #expect(channel.enqueue(EgressTunnelMessage(.open(streamID: 4, host: "custom-site.example.org", port: 443, initialWindowBytes: 65_536))))
        let ack4 = await collector.waitForOpenAck(streamID: 4)
        #expect(ack4?.accepted == false)
        #expect(ack4?.rejectReason == .upstreamUntrusted)

        await gateway.shutdownAll()
    }

    @Test("Revocation during in-flight slow dial closes late socket immediately and never sends openAck(accepted: true)")
    func revocationDuringSlowDialRace() async {
        let gate = AsyncGate()
        let lateStream = MockEchoStream()
        let collector = MessageCollector()
        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                await gate.wait()
                return lateStream
            }
        )

        let epoch = UUID()
        let channel = await gateway.attachViewer(viewerID: "v1", epoch: epoch, authorized: true) { msg, _ in
            collector.append(msg)
            return true
        }

        // Start a slow dial.
        #expect(channel.enqueue(EgressTunnelMessage(.open(streamID: 1, host: "chatgpt.com", port: 443, initialWindowBytes: 65_536))))
        for _ in 0..<40 where await gateway.diagnostics(for: "v1")?.pendingDials != 1 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await gateway.diagnostics(for: "v1")?.pendingDials == 1)

        // Revoke authorization WHILE dial is suspended.
        let started = ContinuousClock.now
        await gateway.setViewerAuthorization(viewerID: "v1", authorized: false)
        let revokeDuration = started.duration(to: .now)
        #expect(revokeDuration < .milliseconds(200))
        #expect(await gateway.diagnostics(for: "v1")?.pendingDials == 0)

        // Now let the late dial return a live socket; it MUST be closed immediately and NEVER acknowledged.
        await gate.open()
        try? await Task.sleep(for: .milliseconds(40))
        #expect(await lateStream.wasClosed)
        #expect(await gateway.diagnostics(for: "v1")?.activeStreams == 0)
        let allMessages = collector.snapshot()
        let acceptedAcks = allMessages.filter {
            if case .openAck(1, true, _, _) = $0.operation {
                return true
            }
            return false
        }
        #expect(acceptedAcks.isEmpty)

        await gateway.shutdownAll()
    }

    @Test("Repeated handshake on same epoch preserves active streams and republishes policyUpdate")
    func repeatedHandshakePreservesActiveStreams() async {
        let collector = MessageCollector()
        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in MockEchoStream() }
        )
        let epoch = UUID()
        let send: HostEgressGateway.SendClosure = { msg, _ in
            collector.append(msg)
            return true
        }
        let channel = await gateway.attachViewer(viewerID: "v1", epoch: epoch, authorized: true, send: send)
        #expect(channel.enqueue(EgressTunnelMessage(.open(streamID: 1, host: "api.openai.com", port: 443, initialWindowBytes: 65_536))))
        let ack = await collector.waitForOpenAck(streamID: 1)
        #expect(ack?.accepted == true)
        #expect(await gateway.diagnostics(for: "v1")?.activeStreams == 1)

        // Simulate repeated peerHello on the same connection epoch.
        _ = await gateway.attachViewer(viewerID: "v1", epoch: epoch, authorized: true, send: send)
        #expect(await gateway.diagnostics(for: "v1")?.activeStreams == 1)
        let policyCount = collector.snapshot().filter {
            if case .policyUpdate(true) = $0.operation {
                return true
            }
            return false
        }.count
        #expect(policyCount >= 2)

        await gateway.shutdownAll()
    }

    // MARK: - Full Dual-Protocol Loopback Integration (HTTP CONNECT + SOCKS5 on Same Port)

    @Test("Same fixed port serves authenticated HTTP CONNECT and SOCKS5 ATYP=0x03 with 512 KiB windowing, fail-closed, and <200 ms teardown")
    func endToEndDualProtocolSamePort() async throws {
        let password = "secret-test-token-123"
        let relayHosts: Set = ["relay.ctrlx.example.com"]
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.testclient")

        // Create a loopback mock echo server acting as the remote upstream destination.
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        let dialShouldFail = ToggleBox(false)
        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            selfRelayHosts: relayHosts,
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                if dialShouldFail.get() {
                    throw EgressConnectionError.failed("Simulated upstream dial failure")
                }
                return try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )

        let proxy = LocalEgressProxy(
            hostID: "host-a",
            port: 0,
            username: "ctrlx",
            password: password,
            selfRelayHosts: relayHosts
        )
        let port = try await proxy.start()
        defer {
            Task {
                await proxy.stop()
                await gateway.shutdownAll()
            }
        }

        // 1. Fail-Closed BEFORE remote session is attached -> HTTP 503 & SOCKS5 0x04.
        let offlineHTTP = try await rawHTTPConnect(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        #expect(offlineHTTP.statusLine.contains("503"))
        let offlineSOCKS = try await rawSOCKS5Connect(port: port, host: "api.openai.com", targetPort: 443, username: "ctrlx", password: password, queue: testQueue)
        #expect(offlineSOCKS.replyCode == 0x04)

        // 2. Wire LocalEgressProxy <-> HostEgressGateway over an in-memory bidirectional E2EE-equivalent pipe.
        let epoch = UUID()
        let hostInbound = await gateway.attachViewer(viewerID: "viewer-b", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await proxy.attachRemoteSession(epoch: epoch, authorized: true) { msg, msgEpoch in
            _ = msgEpoch
            return hostInbound.enqueue(msg)
        }
        await gateway.publishPolicyUpdate(viewerID: "viewer-b")

        // 3. HTTP auth failure -> 407; plain HTTP -> 405; self-Relay anti-loop -> 403.
        let unauthHTTP = try await rawHTTPConnect(port: port, target: "api.openai.com:443", auth: nil, queue: testQueue)
        #expect(unauthHTTP.statusLine.contains("407"))
        let wrongAuthHTTP = try await rawHTTPConnect(port: port, target: "api.openai.com:443", auth: "ctrlx:wrong", queue: testQueue)
        #expect(wrongAuthHTTP.statusLine.contains("407"))
        let plainHTTP = try await rawPlainHTTPGet(port: port, queue: testQueue)
        #expect(plainHTTP.contains("405"))
        let loopHTTP = try await rawHTTPConnect(port: port, target: "relay.ctrlx.example.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        #expect(loopHTTP.statusLine.contains("403"))

        // 4. P1 check: when remote dial fails, client MUST receive 502 (NEVER premature 200!).
        dialShouldFail.set(true)
        let dialFailHTTP = try await rawHTTPConnect(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        #expect(dialFailHTTP.statusLine.contains("502"))
        dialShouldFail.set(false)

        // 5. HTTP CONNECT end-to-end 512 KiB echo (exercises 256 KiB credit window + 64 KiB windowUpdate).
        let payload512K = Data((0..<(512 * 1_024)).map { UInt8(($0 &* 37 &+ 11) & 0xFF) })
        let httpEchoed = try await httpConnectEcho(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", payload: payload512K, queue: testQueue)
        #expect(SHA256.hash(data: httpEchoed) == SHA256.hash(data: payload512K))

        // 6. SOCKS5 on the EXACT SAME PORT: rejects no-auth, wrong pass, UDP ASSOCIATE, IPv4 Fake-IP; succeeds on ATYP=0x03.
        let noAuthReply = try await rawSOCKS5NoAuth(port: port, queue: testQueue)
        #expect(noAuthReply == Data([0x05, 0xFF]))
        let udpReply = try await rawSOCKS5CustomRequest(port: port, username: "ctrlx", password: password, cmd: 0x03, atyp: 0x03, host: "api.openai.com", targetPort: 443, queue: testQueue)
        #expect(udpReply == 0x07)
        let ipv4Reply = try await rawSOCKS5IPv4Request(port: port, username: "ctrlx", password: password, ipv4: [198, 18, 0, 1], targetPort: 443, queue: testQueue)
        #expect(ipv4Reply == 0x08)

        let payload192K = Data((0..<(192 * 1_024)).map { UInt8(($0 &* 73 &+ 5) & 0xFF) })
        let socksEchoed = try await socks5Echo(port: port, host: "cloudcode-pa.googleapis.com", targetPort: 443, username: "ctrlx", password: password, payload: payload192K, queue: testQueue)
        #expect(SHA256.hash(data: socksEchoed) == SHA256.hash(data: payload192K))

        // 7. Live revocation tears down active stream in < 200 ms locally and rejects subsequent opens.
        let conn = try await openAuthenticatedHTTPConnectSocket(port: port, target: "chatgpt.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        defer { conn.cancel() }
        let revokeStart = ContinuousClock.now
        await gateway.setViewerAuthorization(viewerID: "viewer-b", authorized: false)
        // Wait until proxy sees revocation and closes active stream.
        for _ in 0..<40 where await proxy.diagnostics().activeStreams > 0 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let revokeElapsed = revokeStart.duration(to: .now)
        #expect(revokeElapsed < .milliseconds(200))
        #expect(await proxy.diagnostics().activeStreams == 0)
        #expect(await gateway.diagnostics(for: "viewer-b")?.activeStreams == 0)

        let postRevokeHTTP = try await rawHTTPConnect(port: port, target: "chatgpt.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        #expect(postRevokeHTTP.statusLine.contains("503"))
    }

    @Test("LocalEgressProxyManager allocates unique ports, detects conflicts, and formats Surge HTTP/SOCKS5 lines")
    @MainActor
    func localProxyManagerPortAllocationAndSurgeFormatting() async throws {
        let preferences = PreferencesService.inMemory()
        let secrets = SecretsService.inMemory()
        let settings = withDependencies {
            $0[PreferencesService.self] = preferences
        } operation: {
            AppSettings()
        }

        let hostA = PairedHost(id: "host-a", hostName: "Home Mini", username: "alice", partnerPublicKey: "kA", partnerPublicKeyId: "idA")
        let hostB = PairedHost(id: "host-b", hostName: "Studio", username: "alice", partnerPublicKey: "kB", partnerPublicKeyId: "idB")
        let hostC = PairedHost(id: "host-c", hostName: "Studio", username: "alice", partnerPublicKey: "kC", partnerPublicKeyId: "idC")
        settings.addHostPairing(hostA)
        settings.addHostPairing(hostB)
        settings.addHostPairing(hostC)

        let pA = settings.suggestedLocalEgressPort(for: hostA.id)
        #expect(pA == EgressLimits.defaultLocalProxyStartPort)
        settings.setLocalEgressProxyConfig(LocalEgressProxyConfig(enabled: true, port: pA), for: hostA.id)

        let pB = settings.suggestedLocalEgressPort(for: hostB.id)
        #expect(pB == pA + 1)
        #expect(settings.conflictingLocalEgressHostID(forPort: pA, excluding: hostB.id) == hostA.id)
        #expect(settings.conflictingLocalEgressHostID(forPort: pB, excluding: hostB.id) == nil)
        // A disabled config holding an already-occupied port must re-allocate a free port (Review #9).
        settings.setLocalEgressProxyConfig(LocalEgressProxyConfig(enabled: false, port: pA), for: hostB.id)
        #expect(settings.suggestedLocalEgressPort(for: hostB.id) == pA + 1)

        let manager = withDependencies {
            $0[SecretsService.self] = secrets
        } operation: {
            LocalEgressProxyManager()
        }
        manager.configure(settings: settings, viewerConnectionManager: nil, onActivePortsChanged: { _ in })

        let httpLine = try await manager.surgeProxyLine(for: hostA, port: pA, protocol: .http)
        let socksLine = try await manager.surgeProxyLine(for: hostA, port: pA, protocol: .socks5)
        #expect(httpLine.hasPrefix("CtrlX-Home-Mini = http, 127.0.0.1, \(pA), ctrlx, "))
        #expect(httpLine.contains("test-url=https://www.googleapis.com/generate_204"))
        #expect(socksLine.hasPrefix("CtrlX-Home-Mini = socks5, 127.0.0.1, \(pA), ctrlx, "))

        // Same-named Hosts disambiguate Surge node names by appending their fixed port (Review #14).
        let studioBLine = try await manager.surgeProxyLine(for: hostB, port: pB, protocol: .http)
        let studioCLine = try await manager.surgeProxyLine(for: hostC, port: pB + 1, protocol: .http)
        #expect(studioBLine.hasPrefix("CtrlX-Studio-\(pB) = http, 127.0.0.1, \(pB), ctrlx, "))
        #expect(studioCLine.hasPrefix("CtrlX-Studio-\(pB + 1) = http, 127.0.0.1, \(pB + 1), ctrlx, "))
        #expect(manager.surgeNodeName(for: hostB, port: pB) == "CtrlX-Studio-\(pB)")
        #expect(manager.surgeNodeName(for: hostA, port: pA) == "CtrlX-Home-Mini")

        let rules = manager.surgeRecommendedRulesSnippet(nodeName: "CtrlX-Home-Mini", relayServerURL: "wss://relay.ctrlx.example.com/api/ws")
        #expect(rules.contains("PROCESS-NAME,CtrlX,DIRECT"))
        #expect(rules.contains("DOMAIN,relay.ctrlx.example.com,DIRECT"))
        #expect(rules.contains("REJECT-NO-DROP"))
    }

    @Test("Slow remote TCP receiver applies credit backpressure and resumes cleanly with zero byte loss")
    func slowRemoteReceiverBackpressureEndToEnd() async throws {
        let password = "slow-receiver-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.slowreceiver")
        let slowStream = SlowDrainSinkStream(pauseAfterBytes: 128 * 1_024)

        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in slowStream }
        )
        let proxy = LocalEgressProxy(
            hostID: "host-slow",
            port: 0,
            username: "ctrlx",
            password: password
        )
        let port = try await proxy.start()
        defer {
            Task {
                await proxy.stop()
                await gateway.shutdownAll()
            }
        }

        let epoch = UUID()
        let hostInbound = await gateway.attachViewer(viewerID: "viewer-slow", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await proxy.attachRemoteSession(epoch: epoch, authorized: true) { msg, _ in
            hostInbound.enqueue(msg)
        }
        await gateway.publishPolicyUpdate(viewerID: "viewer-slow")

        let conn = try await openAuthenticatedHTTPConnectSocket(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        defer { conn.cancel() }

        let totalPayload = Data((0..<(384 * 1_024)).map { UInt8(($0 &* 29 &+ 7) & 0xFF) })
        let sendTask = Task {
            var offset = 0
            while offset < totalPayload.count {
                let end = min(offset + 32_768, totalPayload.count)
                try await EgressConnectionIO.sendAll(totalPayload.subdata(in: offset..<end), on: conn)
                offset = end
            }
        }

        // Wait until the slow receiver pauses after the initial 128 KiB.
        for _ in 0..<80 where await !slowStream.isPaused {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await slowStream.isPaused)
        let bytesWhilePaused = await slowStream.receivedCount
        #expect(bytesWhilePaused >= 128 * 1_024)
        #expect(bytesWhilePaused < totalPayload.count)

        // Hold backpressure briefly, verify stream stays healthy, then release slow receiver.
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await proxy.diagnostics().activeStreams == 1)
        await slowStream.resumeDrain()

        try await sendTask.value
        for _ in 0..<200 where await slowStream.receivedCount < totalPayload.count {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let received = await slowStream.receivedData
        #expect(received.count == totalPayload.count)
        #expect(SHA256.hash(data: received) == SHA256.hash(data: totalPayload))
    }

    @Test("HostTerminalConnection refuses egressTunnel without v2 + CXP3 + egress capability (no legacy downgrade)")
    func hostTerminalConnectionRefusesDowngradedEgress() async {
        await withDependencies {
            $0[SecretsService.self] = .inMemory()
        } operation: {
            let crypto = E2EEService(keyPair: StoredKeyPair.generateNew())
            let transport = RelayPeerTransport()
            let socket = URLSession(configuration: .ephemeral).webSocketTask(with: URL(string: "wss://127.0.0.1:1/ws")!)
            defer { socket.cancel() }

            let connection = HostTerminalConnection(
                socket: socket,
                crypto: crypto,
                transport: transport,
                viewerID: "v-legacy",
                streams: nil,
                executor: nil,
                pingInterval: 60,
                pongTimeout: 60,
                deliver: { _, _, _, _ in },
                failed: { },
                fitCommitted: { }
            )
            let epoch = await connection.currentEpoch
            let egressMsg = WebSocketMessage.egressTunnel(EgressTunnelMessage(.policyUpdate(authorized: true)))

            // Case 1: v2 disabled -> MUST refuse, never fall back to legacy JSON.
            await connection.configure(ready: true, transport: false, binaryAttachments: false, egressEnabled: false, peer: nil, expectedEpoch: epoch)
            #expect(await connection.sendEncrypted(egressMsg) == false)

            // Case 2: v2 enabled, CXP3 disabled -> MUST refuse.
            await connection.configure(ready: true, transport: true, binaryAttachments: false, egressEnabled: true, peer: nil, expectedEpoch: epoch)
            #expect(await connection.sendEncrypted(egressMsg) == false)

            // Case 3: v2 + CXP3 enabled, peer lacks egress capability -> MUST refuse.
            await connection.configure(ready: true, transport: true, binaryAttachments: true, egressEnabled: false, peer: nil, expectedEpoch: epoch)
            #expect(await connection.sendEncrypted(egressMsg) == false)

            await connection.close()
        }
    }

    // MARK: - Review Round 1 Regression Tests (#1–#14)

    @Test("Review #1: PairingManager unpair and unpairAll immediately revoke active HostEgressGateway streams even when Relay delete fails")
    @MainActor
    func pairingManagerUnpairImmediatelyRevokesGateway() async {
        let preferences = PreferencesService.inMemory()
        let settings = withDependencies {
            $0[PreferencesService.self] = preferences
        } operation: {
            AppSettings()
        }
        settings.addPairing(PairedViewer(
            id: "v-a",
            deviceName: "Mac A",
            partnerPublicKey: "kA",
            partnerPublicKeyId: "kidA",
            supportsEgressClient: true,
            pairingOrigin: .standard
        ))
        settings.addPairing(PairedViewer(
            id: "v-b",
            deviceName: "Mac B",
            partnerPublicKey: "kB",
            partnerPublicKeyId: "kidB",
            supportsEgressClient: true,
            pairingOrigin: .standard
        ))
        #expect(settings.setViewerEgressAuthorized(true, for: "v-a"))
        #expect(settings.setViewerEgressAuthorized(true, for: "v-b"))

        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in MockEchoStream() }
        )
        defer { Task { await gateway.shutdownAll() } }

        let colA = MessageCollector()
        let colB = MessageCollector()
        let chA = await gateway.attachViewer(viewerID: "v-a", epoch: UUID(), authorized: true) { msg, _ in
            colA.append(msg)
            return true
        }
        let chB = await gateway.attachViewer(viewerID: "v-b", epoch: UUID(), authorized: true) { msg, _ in
            colB.append(msg)
            return true
        }
        #expect(chA.enqueue(EgressTunnelMessage(.open(streamID: 1, host: "api.openai.com", port: 443, initialWindowBytes: 65_536))))
        #expect(chB.enqueue(EgressTunnelMessage(.open(streamID: 1, host: "api.openai.com", port: 443, initialWindowBytes: 65_536))))
        #expect(await colA.waitForOpenAck(streamID: 1)?.accepted == true)
        #expect(await colB.waitForOpenAck(streamID: 1)?.accepted == true)

        let pairingManager = withDependencies {
            $0[PreferencesService.self] = preferences
            $0[SecretsService.self] = .inMemory()
            $0[PairingAPIClient.self].delete = { _, _ in
                throw URLError(.notConnectedToInternet)
            }
        } operation: {
            PairingManager(settings: settings, e2eeService: E2EEService(keyPair: StoredKeyPair.generateNew()))
        }
        pairingManager.onViewersUnpaired = { ids in
            for id in ids {
                await gateway.resetViewer(viewerID: id)
            }
        }

        // Single unpair tears down v-a immediately while leaving v-b untouched.
        await pairingManager.unpair(deviceId: "v-a")
        #expect(await gateway.diagnostics(for: "v-a") == nil)
        #expect(await gateway.diagnostics(for: "v-b")?.activeStreams == 1)

        // unpairAll tears down remaining v-b immediately.
        await pairingManager.unpairAll()
        #expect(await gateway.diagnostics(for: "v-b") == nil)
    }

    @Test("Review #2: Revoking upstream trust or tightening policy during in-flight route resolution or dial rejects non-allowlist dial while preserving allowlist dial")
    func revokingUpstreamTrustDuringInFlightRouteAndDial() async {
        let upstreamA = EgressUpstreamEndpoint(scheme: .http, host: "127.0.0.1", port: 6_152)
        let routeGate = AsyncGate()
        let dialGate = AsyncGate()
        let lateSocket = MockEchoStream()
        let dialCount = ToggleBox(false)
        let collector = MessageCollector()

        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(
                allowAllPublicDomains: true,
                upstreamMode: .explicitProxy,
                explicitUpstreamProxyURL: upstreamA.fingerprint,
                trustedUpstreamFingerprint: upstreamA.fingerprint
            ),
            routeResolver: { host, _, _, _ in
                if host == "custom-route-pause.example.org" {
                    await routeGate.wait()
                }
                return .upstreamProxy(upstreamA)
            },
            dialer: { plan in
                if case let .httpConnectUpstream(_, targetHost, _) = plan, targetHost == "custom-dial-pause.example.org" {
                    dialCount.set(true)
                    await dialGate.wait()
                    return lateSocket
                }
                return MockEchoStream()
            }
        )
        defer { Task { await gateway.shutdownAll() } }

        let epoch = UUID()
        let channel = await gateway.attachViewer(viewerID: "v1", epoch: epoch, authorized: true) { msg, _ in
            collector.append(msg)
            return true
        }

        // Start 3 concurrent dials: (1) paused in routeResolver, (2) paused in dialer, (3) built-in allowlist domain.
        #expect(channel.enqueue(EgressTunnelMessage(.open(streamID: 1, host: "custom-route-pause.example.org", port: 443, initialWindowBytes: 65_536))))
        #expect(channel.enqueue(EgressTunnelMessage(.open(streamID: 2, host: "custom-dial-pause.example.org", port: 443, initialWindowBytes: 65_536))))
        #expect(channel.enqueue(EgressTunnelMessage(.open(streamID: 3, host: "api.openai.com", port: 443, initialWindowBytes: 65_536))))

        // Wait until stream 2 entered dialer and stream 3 succeeded.
        for _ in 0..<80 where !dialCount.get() {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await collector.waitForOpenAck(streamID: 3)?.accepted == true)

        // Revoke upstream trust while stream 1 is in routeResolver and stream 2 is in dialer!
        await gateway.updatePolicy(EgressGatewayPolicy(
            allowAllPublicDomains: true,
            upstreamMode: .explicitProxy,
            explicitUpstreamProxyURL: upstreamA.fingerprint,
            trustedUpstreamFingerprint: nil
        ))

        // Release both gates.
        await routeGate.open()
        await dialGate.open()

        let ack1 = await collector.waitForOpenAck(streamID: 1)
        let ack2 = await collector.waitForOpenAck(streamID: 2)
        #expect(ack1?.accepted == false)
        #expect(ack1?.rejectReason == .upstreamUntrusted)
        #expect(ack2?.accepted == false)
        #expect(ack2?.rejectReason == .upstreamUntrusted)

        try? await Task.sleep(for: .milliseconds(30))
        #expect(await lateSocket.wasClosed)
        // Allowlist stream 3 remains active!
        #expect(await gateway.diagnostics(for: "v1")?.activeStreams == 1)
    }

    @Test("Review #3: Graceful EOF drains queued tail bytes to slow writer before close while abortive reset cancels immediately")
    func gracefulEOFDrainsTailBytesWithoutTruncation() async {
        let slowStream = SlowDrainSinkStream(pauseAfterBytes: 16 * 1_024)
        let collector = MessageCollector()
        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in slowStream }
        )
        defer { Task { await gateway.shutdownAll() } }

        let epoch = UUID()
        let channel = await gateway.attachViewer(viewerID: "v-eof", epoch: epoch, authorized: true) { msg, _ in
            collector.append(msg)
            return true
        }
        #expect(channel.enqueue(EgressTunnelMessage(.open(streamID: 1, host: "api.openai.com", port: 443, initialWindowBytes: 262_144))))
        #expect(await collector.waitForOpenAck(streamID: 1)?.accepted == true)

        let chunk1 = Data(repeating: 0x11, count: 20 * 1_024)
        let chunk2 = Data(repeating: 0x22, count: 20 * 1_024)
        let chunk3 = Data(repeating: 0x33, count: 12 * 1_024)
        var expected = Data()
        expected.append(chunk1)
        expected.append(chunk2)
        expected.append(chunk3)

        // Enqueue chunks immediately followed by graceful EOF while slow writer is paused on chunk1.
        #expect(channel.enqueue(EgressTunnelMessage(.data(streamID: 1, payload: chunk1))))
        #expect(channel.enqueue(EgressTunnelMessage(.data(streamID: 1, payload: chunk2))))
        #expect(channel.enqueue(EgressTunnelMessage(.data(streamID: 1, payload: chunk3))))
        #expect(channel.enqueue(EgressTunnelMessage(.close(streamID: 1, reason: .eof))))

        for _ in 0..<80 where await !slowStream.isPaused {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await slowStream.isPaused)
        // Release slow writer; graceful drain MUST finish delivering chunk2 and chunk3 + finishWriting before close.
        await slowStream.resumeDrain()

        for _ in 0..<100 where await !slowStream.wasClosed {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await slowStream.wasClosed)
        #expect(await slowStream.didFinishWriting)
        let written = await slowStream.receivedData
        #expect(written.count == expected.count)
        #expect(SHA256.hash(data: written) == SHA256.hash(data: expected))
    }

    @Test("Review #2 (Round 2): Switching upstream mode from .direct to .automatic during paused DNS invalidates in-flight dial")
    func upstreamModeSwitchDirectToAutomaticInvalidatesInFlightDial() async {
        let dnsEntered = AsyncGate()
        let dnsRelease = AsyncGate()
        let dialerCalled = ToggleBox(false)
        let collector = MessageCollector()

        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            routeResolver: { _, _, policy, _ in
                switch policy.upstreamMode {
                case .direct:
                    .direct
                case .automatic:
                    .rejected(.pacUnsupported)
                case .explicitProxy:
                    .rejected(.dialFailed)
                }
            },
            dnsResolver: { _, _ in
                await dnsEntered.open()
                await dnsRelease.wait()
                return .success(["142.250.190.46"])
            },
            dialer: { _ in
                dialerCalled.set(true)
                return MockEchoStream()
            }
        )
        defer { Task { await gateway.shutdownAll() } }

        let epoch = UUID()
        let channel = await gateway.attachViewer(viewerID: "v-mode", epoch: epoch, authorized: true) { msg, _ in
            collector.append(msg)
            return true
        }

        // Start a `.direct` dial and wait until it is suspended inside `dnsResolver`.
        #expect(channel.enqueue(EgressTunnelMessage(.open(streamID: 1, host: "api.openai.com", port: 443, initialWindowBytes: 65_536))))
        await dnsEntered.wait()

        // Switch upstream mode from `.direct` to `.automatic` (whose resolver returns `.pacUnsupported`).
        await gateway.updatePolicy(EgressGatewayPolicy(upstreamMode: .automatic))

        // Release the suspended DNS lookup; the stale direct dial MUST be invalidated and NEVER call `dialer`.
        await dnsRelease.open()
        let ack1 = await collector.waitForOpenAck(streamID: 1)
        #expect(ack1?.accepted == false)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(dialerCalled.get() == false)
        #expect(await gateway.diagnostics(for: "v-mode")?.pendingDials == 0)
        #expect(await gateway.diagnostics(for: "v-mode")?.activeStreams == 0)

        // New dial under `.automatic` resolves fresh policy and rejects with `.pacUnsupported`.
        #expect(channel.enqueue(EgressTunnelMessage(.open(streamID: 2, host: "api.openai.com", port: 443, initialWindowBytes: 65_536))))
        let ack2 = await collector.waitForOpenAck(streamID: 2)
        #expect(ack2?.accepted == false)
        #expect(ack2?.rejectReason == .pacUnsupported)
        #expect(dialerCalled.get() == false)
    }

    @Test("Review #3 (Round 2): Real loopback TCP graceful EOF drains tail bytes on both Host A and Host B without killing NWConnection, while abortive revocation cancels in < 200 ms")
    func realLoopbackTCPGracefulEOFDrainsTailBytesWithoutTruncation() async throws {
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.realtcpeof")
        let password = "real-tcp-eof-secret"

        // Part A: Host A real NWConnection drain while reverse readTask stays genuinely parked in receiveChunk.
        let sinkServer = try await LoopbackPausableSinkServer.start()
        defer { Task { await sinkServer.stop() } }

        let collector = MessageCollector()
        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: sinkServer.port), queue: testQueue)
            }
        )
        defer { Task { await gateway.shutdownAll() } }

        let epoch = UUID()
        let hostInbound = await gateway.attachViewer(viewerID: "v-realtcp", epoch: epoch, authorized: true) { msg, _ in
            collector.append(msg)
            return true
        }
        #expect(hostInbound.enqueue(EgressTunnelMessage(.open(streamID: 1, host: "api.openai.com", port: 443, initialWindowBytes: 262_144))))
        #expect(await collector.waitForOpenAck(streamID: 1)?.accepted == true)
        await sinkServer.waitForAcceptedCount(1)

        // Build 24 distinct 32 KiB chunks (768 KiB total, exceeding macOS loopback TCP buffers)
        // and send them immediately followed by EOF while the real TCP receiver is paused
        // and Host A's readTask is genuinely parked inside `EgressConnectionIO.receiveChunk`.
        var expectedHostBytes = Data()
        for i in 0..<24 {
            let chunk = Data(repeating: UInt8(0x20 + i), count: 32 * 1_024)
            expectedHostBytes.append(chunk)
            #expect(hostInbound.enqueue(EgressTunnelMessage(.data(streamID: 1, payload: chunk))))
        }
        #expect(hostInbound.enqueue(EgressTunnelMessage(.close(streamID: 1, reason: .eof))))

        // Wait until graceful EOF enters draining (readTask.cancel() has already fired on the live NWConnection).
        for _ in 0..<80 where await gateway.diagnostics(for: "v-realtcp")?.drainingStreams != 1 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await gateway.diagnostics(for: "v-realtcp")?.activeStreams == 0)
        // Now allow the real loopback TCP receiver to consume everything until TCP EOF.
        await sinkServer.resumeConsuming()
        let sinkResult = try await sinkServer.waitForFinishedConnection(index: 0, timeout: .seconds(5))
        #expect(sinkResult.sawEOF == true)
        #expect(sinkResult.data.count == expectedHostBytes.count)
        #expect(SHA256.hash(data: sinkResult.data) == SHA256.hash(data: expectedHostBytes))
        for _ in 0..<80 where await gateway.diagnostics(for: "v-realtcp")?.drainingStreams != 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gateway.diagnostics(for: "v-realtcp")?.activeStreams == 0)
        #expect(await gateway.diagnostics(for: "v-realtcp")?.drainingStreams == 0)

        // Part B: Host B (LocalEgressProxy) real NWConnection drain while client readTask is parked in receiveChunk.
        let proxy = LocalEgressProxy(hostID: "host-realtcp", port: 0, username: "ctrlx", password: password)
        let proxyPort = try await proxy.start()
        defer { Task { await proxy.stop() } }

        let proxyEpoch = UUID()
        _ = await proxy.attachRemoteSession(epoch: proxyEpoch, authorized: true) { msg, msgEpoch in
            if case let .open(streamID, _, _, _) = msg.operation {
                Task {
                    await proxy.enqueueRemoteInbound(
                        epoch: msgEpoch,
                        message: EgressTunnelMessage(.openAck(streamID: streamID, accepted: true, initialWindowBytes: 262_144, rejectReason: nil))
                    )
                }
            }
            return true
        }

        let clientConn = try await openAuthenticatedHTTPConnectSocket(port: proxyPort, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        defer { clientConn.cancel() }
        for _ in 0..<80 where await proxy.diagnostics().activeStreams != 1 {
            try? await Task.sleep(for: .milliseconds(5))
        }

        // Send 24 × 32 KiB chunks (768 KiB) + immediate EOF from remote while clientConn is paused
        // and LocalEgressProxy's pumpClientToRemote is parked inside real EgressConnectionIO.receiveChunk.
        var expectedProxyBytes = Data()
        for i in 0..<24 {
            let chunk = Data(repeating: UInt8(0x60 + i), count: 32 * 1_024)
            expectedProxyBytes.append(chunk)
            await proxy.enqueueRemoteInbound(epoch: proxyEpoch, message: EgressTunnelMessage(.data(streamID: 1, payload: chunk)))
        }
        await proxy.enqueueRemoteInbound(epoch: proxyEpoch, message: EgressTunnelMessage(.close(streamID: 1, reason: .eof)))

        for _ in 0..<80 where await proxy.diagnostics().drainingStreams != 1 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await proxy.diagnostics().activeStreams == 0)
        // Now read from clientConn until real TCP EOF and verify zero truncated bytes.
        var clientReceived = Data()
        var clientSawEOF = false
        while true {
            let chunk = try await EgressConnectionIO.receiveChunk(from: clientConn, minLength: 1, maxLength: 32_768)
            if !chunk.data.isEmpty {
                clientReceived.append(chunk.data)
            }
            if chunk.isEOF {
                clientSawEOF = true
                break
            }
        }
        #expect(clientSawEOF == true)
        #expect(clientReceived.count == expectedProxyBytes.count)
        #expect(SHA256.hash(data: clientReceived) == SHA256.hash(data: expectedProxyBytes))
        for _ in 0..<80 where await proxy.diagnostics().drainingStreams != 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await proxy.diagnostics().activeStreams == 0)
        #expect(await proxy.diagnostics().drainingStreams == 0)

        // Part C: Abortive revocation cancels both an active real-TCP stream and a paused draining stream in < 200 ms.
        await sinkServer.pauseConsuming()
        #expect(hostInbound.enqueue(EgressTunnelMessage(.open(streamID: 2, host: "api.openai.com", port: 443, initialWindowBytes: 262_144))))
        #expect(await collector.waitForOpenAck(streamID: 2)?.accepted == true)
        #expect(hostInbound.enqueue(EgressTunnelMessage(.open(streamID: 3, host: "api.openai.com", port: 443, initialWindowBytes: 262_144))))
        #expect(await collector.waitForOpenAck(streamID: 3)?.accepted == true)
        await sinkServer.waitForAcceptedCount(3)

        let abortStart = ContinuousClock.now
        await gateway.setViewerAuthorization(viewerID: "v-realtcp", authorized: false)
        for _ in 0..<100 {
            let diag = await gateway.diagnostics(for: "v-realtcp")
            if diag?.activeStreams == 0, diag?.drainingStreams == 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        let abortElapsed = abortStart.duration(to: .now)
        #expect(abortElapsed < .milliseconds(200))
        #expect(await gateway.diagnostics(for: "v-realtcp")?.activeStreams == 0)
        #expect(await gateway.diagnostics(for: "v-realtcp")?.drainingStreams == 0)
    }

    @Test("Review #4: 13 idle 63 KiB streams flush window updates and never block the 14th active stream")
    func thirteenIdleStreamsDoNotBlockFourteenthStream() async throws {
        let password = "idle-streams-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.idlestreams")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        let proxy = LocalEgressProxy(hostID: "host-idle", port: 0, username: "ctrlx", password: password)
        let port = try await proxy.start()
        defer {
            Task {
                await proxy.stop()
                await gateway.shutdownAll()
            }
        }

        let epoch = UUID()
        let hostInbound = await gateway.attachViewer(viewerID: "viewer-idle", epoch: epoch, authorized: true, maxChunkBytes: 32_768, publishPolicy: false) { msg, msgEpoch in
            await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await proxy.attachRemoteSession(epoch: epoch, authorized: true, maxChunkBytes: 32_768) { msg, _ in
            hostInbound.enqueue(msg)
        }
        await gateway.publishPolicyUpdate(viewerID: "viewer-idle")

        // Open 13 persistent connections, echo 63 KiB on each (< 64 KiB threshold), and keep all 13 open & idle.
        var idleSockets: [NWConnection] = []
        defer {
            for s in idleSockets {
                s.cancel()
            }
        }
        let payload63K = Data(repeating: 0x42, count: 63 * 1_024)
        for _ in 0..<13 {
            let conn = try await openAuthenticatedHTTPConnectSocket(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
            idleSockets.append(conn)
            let echoed = try await echoPayload(payload63K, over: conn)
            #expect(echoed.count == payload63K.count)
        }

        // Wait briefly for the 25 ms idle windowUpdate flush, then open stream 14 and transfer 64 KiB cleanly.
        try? await Task.sleep(for: .milliseconds(80))
        let payload64K = Data(repeating: 0x99, count: 64 * 1_024)
        let echoed14 = try await httpConnectEcho(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", payload: payload64K, queue: testQueue)
        #expect(SHA256.hash(data: echoed14) == SHA256.hash(data: payload64K))
    }

    @Test("Review #5: Stopping and restarting local proxy on same Relay epoch notifies Host A (active + pending dial) and uses non-colliding stream IDs")
    func localProxyRestartClosesRemoteStreamsAndIncrementsStreamIDs() async throws {
        let password = "restart-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.restart")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        let slowDialEntered = AsyncGate()
        let slowDialGate = AsyncGate()
        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { host, _ in
                if host == "chatgpt.com" {
                    return .success(["142.250.190.47"])
                }
                return .success(["142.250.190.46"])
            },
            dialer: { plan in
                if case let .directPinnedIP(ip, _) = plan, ip == "142.250.190.47" {
                    await slowDialEntered.open()
                    await slowDialGate.wait()
                }
                return try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        defer { Task { await gateway.shutdownAll() } }

        let sharedSequence = EgressStreamIDSequence()
        let proxy1 = LocalEgressProxy(hostID: "host-r", port: 0, username: "ctrlx", password: password, streamIDSequence: sharedSequence)
        let port1 = try await proxy1.start()

        let epoch = UUID()
        let activeProxyBox = ProxyRouterBox(proxy1)
        let hostInbound = await gateway.attachViewer(viewerID: "viewer-r", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            await activeProxyBox.forward(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await proxy1.attachRemoteSession(epoch: epoch, authorized: true) { msg, _ in
            hostInbound.enqueue(msg)
        }
        await gateway.publishPolicyUpdate(viewerID: "viewer-r")

        // Open stream 1 (active) AND stream 2 (parked in Host A pendingDials) on proxy1.
        let conn1 = try await openAuthenticatedHTTPConnectSocket(port: port1, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        defer { conn1.cancel() }
        let pendingConnTask = Task {
            try? await rawHTTPConnect(port: port1, target: "chatgpt.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        }
        await slowDialEntered.wait()
        #expect(await gateway.diagnostics(for: "viewer-r")?.activeStreams == 1)
        #expect(await gateway.diagnostics(for: "viewer-r")?.pendingDials == 1)

        // Stop proxy1 while stream 1 is active and stream 2 is pending dial on the SAME Relay epoch.
        await proxy1.stop()
        await slowDialGate.open()
        _ = await pendingConnTask.value

        // Host A MUST receive `.close` for BOTH stream 1 and stream 2 cleanly.
        for _ in 0..<80 {
            let diag = await gateway.diagnostics(for: "viewer-r")
            if diag?.activeStreams == 0, diag?.pendingDials == 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gateway.diagnostics(for: "viewer-r")?.activeStreams == 0)
        #expect(await gateway.diagnostics(for: "viewer-r")?.pendingDials == 0)

        // Start proxy2 sharing the SAME epoch & streamIDSequence -> allocates streamID 3 and succeeds!
        let proxy2 = LocalEgressProxy(hostID: "host-r", port: 0, username: "ctrlx", password: password, streamIDSequence: sharedSequence)
        let port2 = try await proxy2.start()
        defer { Task { await proxy2.stop() } }
        activeProxyBox.set(proxy2)
        _ = await proxy2.attachRemoteSession(epoch: epoch, authorized: true) { msg, _ in
            hostInbound.enqueue(msg)
        }

        let payload = Data("restarted-proxy-ok".utf8)
        let echoed = try await httpConnectEcho(port: port2, target: "api.openai.com:443", auth: "ctrlx:\(password)", payload: payload, queue: testQueue)
        #expect(echoed == payload)
    }

    @Test("Review #5 (Round 2): Interleaving stop() or openAck timeout with accepted openAck never leaks Host A streams")
    func localProxyStopInterleavedWithAcceptedOpenAckClosesHostStream() async throws {
        let password = "interleave-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.interleave")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        // Case A: Concurrent openAck(accepted: true) racing against proxy.stop() across repeated trials.
        for trial in 0..<8 {
            let ackGate = AsyncGate()
            let ackIntercepted = AsyncGate()
            let gateway = HostEgressGateway(
                policy: EgressGatewayPolicy(upstreamMode: .direct),
                dnsResolver: { _, _ in .success(["142.250.190.46"]) },
                dialer: { _ in
                    try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
                }
            )
            let proxy = LocalEgressProxy(hostID: "host-race-\(trial)", port: 0, username: "ctrlx", password: password)
            let port = try await proxy.start()

            let epoch = UUID()
            let hostInbound = await gateway.attachViewer(viewerID: "v-race-\(trial)", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
                if case .openAck(_, true, _, _) = msg.operation {
                    Task {
                        await ackIntercepted.open()
                        await ackGate.wait()
                        await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
                    }
                    return true
                }
                await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
                return true
            }
            _ = await proxy.attachRemoteSession(epoch: epoch, authorized: true) { msg, _ in
                hostInbound.enqueue(msg)
            }

            let connectTask = Task {
                try? await rawHTTPConnect(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
            }
            await ackIntercepted.wait()
            #expect(await gateway.diagnostics(for: "v-race-\(trial)")?.activeStreams == 1)

            // Deliver openAck(accepted: true) and stop() concurrently to hit the window between
            // `completePendingOpen` and `activeStreams` registration.
            async let deliverAck: Void = ackGate.open()
            async let stopProxy: Void = proxy.stop()
            _ = await (deliverAck, stopProxy)
            _ = await connectTask.value

            for _ in 0..<80 where await gateway.diagnostics(for: "v-race-\(trial)")?.activeStreams != 0 {
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(await gateway.diagnostics(for: "v-race-\(trial)")?.activeStreams == 0)
            await gateway.shutdownAll()
        }

        // Case B: Late openAck(accepted: true) arriving AFTER pendingOpen timed out on a still-live proxy
        // must trigger an explicit `.close` back to Host A so Host A drops the orphaned stream.
        let lateAckGate = AsyncGate()
        let lateAckCaptured = AsyncGate()
        let dropInitialTimeoutClose = ToggleBox(true)
        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in MockEchoStream() }
        )
        defer { Task { await gateway.shutdownAll() } }

        let proxy = LocalEgressProxy(
            hostID: "host-late-ack",
            port: 0,
            username: "ctrlx",
            password: password,
            openAckTimeoutSeconds: 0.06
        )
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }

        let epoch = UUID()
        let hostInbound = await gateway.attachViewer(viewerID: "v-late-ack", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            if case .openAck(_, true, _, _) = msg.operation {
                Task {
                    await lateAckCaptured.open()
                    await lateAckGate.wait()
                    await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
                }
                return true
            }
            await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await proxy.attachRemoteSession(epoch: epoch, authorized: true) { msg, _ in
            if case .close(_, .timeout) = msg.operation, dropInitialTimeoutClose.get() {
                dropInitialTimeoutClose.set(false)
                return true
            }
            return hostInbound.enqueue(msg)
        }

        let timedOutReply = try await rawHTTPConnect(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        #expect(timedOutReply.statusLine.contains("504"))
        await lateAckCaptured.wait()
        #expect(await gateway.diagnostics(for: "v-late-ack")?.activeStreams == 1)

        // Now deliver the late accepted openAck; LocalEgressProxy has no pendingOpen/activeStream
        // and MUST send `.close(streamID, .disconnected)` to release Host A's stream.
        await lateAckGate.open()
        for _ in 0..<80 where await gateway.diagnostics(for: "v-late-ack")?.activeStreams != 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gateway.diagnostics(for: "v-late-ack")?.activeStreams == 0)
    }

    @Test("Review #7 & #9: Disable during suspended Keychain start never resurrects listener, and port conflict never stops healthy running Host")
    @MainActor
    func managerLifecycleSerializationAndConflictPreservation() async throws {
        let preferences = PreferencesService.inMemory()
        let settings = withDependencies {
            $0[PreferencesService.self] = preferences
        } operation: {
            AppSettings()
        }
        let hostA = PairedHost(id: "host-a", hostName: "Alpha", username: "u", partnerPublicKey: "kA", partnerPublicKeyId: "idA")
        let hostB = PairedHost(id: "host-b", hostName: "Beta", username: "u", partnerPublicKey: "kB", partnerPublicKeyId: "idB")
        settings.addHostPairing(hostA)
        settings.addHostPairing(hostB)

        // Subtest A (#7): Suspend loadSecret during ensureRunning, disable host, then release Keychain.
        let keychainEntered = AsyncGate()
        let keychainRelease = AsyncGate()
        let targetAccount = LocalEgressProxyManager.keychainAccount(for: "host-a")
        var customSecrets = SecretsService.inMemory()
        customSecrets.loadSecret = { account in
            if account == targetAccount {
                await keychainEntered.open()
                await keychainRelease.wait()
                return "deterministic-secret-token"
            }
            return "other-secret-token"
        }

        let manager = withDependencies {
            $0[SecretsService.self] = customSecrets
        } operation: {
            LocalEgressProxyManager()
        }
        manager.configure(settings: settings, viewerConnectionManager: nil, onActivePortsChanged: { _ in })
        defer { Task { await manager.stopAll() } }

        settings.setLocalEgressProxyConfig(LocalEgressProxyConfig(enabled: true, port: 0), for: "host-a")
        let startTask = Task { await manager.reconcileAll() }
        await keychainEntered.wait()

        // Disable host-a while startTask is still suspended in Keychain!
        settings.setLocalEgressProxyConfig(LocalEgressProxyConfig(enabled: false, port: 0), for: "host-a")
        let disableTask = Task { await manager.reconcileAll() }
        try? await Task.sleep(for: .milliseconds(20))
        await keychainRelease.open()

        await startTask.value
        await disableTask.value
        #expect(manager.status(for: "host-a").isListening == false)
        #expect(manager.activeLocalPorts.isEmpty)

        // Subtest B (#9): Host A running cleanly; Host B misconfigured to same port MUST NOT stop Host A.
        let cleanManager = withDependencies {
            $0[SecretsService.self] = .inMemory()
        } operation: {
            LocalEgressProxyManager()
        }
        cleanManager.configure(settings: settings, viewerConnectionManager: nil, onActivePortsChanged: { _ in })
        defer { Task { await cleanManager.stopAll() } }

        // Bind Host A on a free ephemeral high port via explicit free port selection.
        let probe = LocalEgressProxy(hostID: "probe", port: 0, password: "p")
        let freePort = try await probe.start()
        await probe.stop()

        settings.setLocalEgressProxyConfig(LocalEgressProxyConfig(enabled: true, port: freePort), for: "host-a")
        await cleanManager.reconcileAll()
        #expect(cleanManager.status(for: "host-a").isListening == true)
        #expect(cleanManager.status(for: "host-a").boundPort == freePort)

        // Now force a conflicting config on host-b with the same port.
        settings.setLocalEgressProxyConfig(LocalEgressProxyConfig(enabled: true, port: freePort), for: "host-b")
        await cleanManager.reconcileAll()

        // Host A MUST remain listening; only Host B fails with conflict error!
        #expect(cleanManager.status(for: "host-a").isListening == true)
        #expect(cleanManager.status(for: "host-a").boundPort == freePort)
        #expect(cleanManager.status(for: "host-b").isListening == false)
        #expect(cleanManager.status(for: "host-b").lastError?.contains("\(freePort)") == true)
    }

    @Test("Review #8: Live Relay queue rejection on windowUpdate or data resets stream and notifies peer instead of deadlocking")
    func relayQueueRejectionResetsStreamCleanly() async {
        let dropWindowUpdate = ToggleBox(true)
        let dropData = ToggleBox(false)
        let collector = MessageCollector()
        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in MockEchoStream() }
        )
        defer { Task { await gateway.shutdownAll() } }

        let epoch = UUID()
        let channel = await gateway.attachViewer(viewerID: "v-q", epoch: epoch, authorized: true) { msg, _ in
            collector.append(msg)
            if case .windowUpdate = msg.operation, dropWindowUpdate.get() {
                return false
            }
            if case .data = msg.operation, dropData.get() {
                return false
            }
            return true
        }

        // Case A: windowUpdate rejected twice on a live Relay -> stream resets and emits `.close(1, .reset)`.
        #expect(channel.enqueue(EgressTunnelMessage(.open(streamID: 1, host: "api.openai.com", port: 443, initialWindowBytes: 65_536))))
        #expect(await collector.waitForOpenAck(streamID: 1)?.accepted == true)
        #expect(channel.enqueue(EgressTunnelMessage(.data(streamID: 1, payload: Data(repeating: 0x7A, count: 64 * 1_024)))))

        var sawResetClose1 = false
        for _ in 0..<80 {
            let active = await gateway.diagnostics(for: "v-q")?.activeStreams ?? -1
            sawResetClose1 = collector.snapshot().contains {
                if case .close(1, .reset) = $0.operation {
                    return true
                }
                return false
            }
            if active == 0, sawResetClose1 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gateway.diagnostics(for: "v-q")?.activeStreams == 0)
        #expect(sawResetClose1)

        // Case B: outbound `.data` rejected on a live Relay -> stream resets and notifies peer with `.close(2, .reset)`.
        dropWindowUpdate.set(false)
        dropData.set(true)
        #expect(channel.enqueue(EgressTunnelMessage(.open(streamID: 2, host: "api.openai.com", port: 443, initialWindowBytes: 65_536))))
        #expect(await collector.waitForOpenAck(streamID: 2)?.accepted == true)
        #expect(channel.enqueue(EgressTunnelMessage(.data(streamID: 2, payload: Data(repeating: 0x5B, count: 1_024)))))

        var sawResetClose2 = false
        for _ in 0..<80 {
            let active = await gateway.diagnostics(for: "v-q")?.activeStreams ?? -1
            sawResetClose2 = collector.snapshot().contains {
                if case .close(2, .reset) = $0.operation {
                    return true
                }
                return false
            }
            if active == 0, sawResetClose2 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gateway.diagnostics(for: "v-q")?.activeStreams == 0)
        #expect(sawResetClose2)
    }

    @Test("Review #8 (Round 2): Sustained Relay queue saturation rejecting .close(.reset) retries until queue recovers and releases both peers' streams and credits")
    func relayQueueSaturationRejectingCloseRecoversBothPeers() async throws {
        let password = "queue-sat-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.queuesat")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        let hostSaturated = ToggleBox(false)
        let proxySaturated = ToggleBox(false)
        let hostRejectedCloses = CounterBox()
        let proxyRejectedCloses = CounterBox()

        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        let proxy = LocalEgressProxy(hostID: "host-sat", port: 0, username: "ctrlx", password: password)
        let port = try await proxy.start()
        defer {
            Task {
                await proxy.stop()
                await gateway.shutdownAll()
            }
        }

        let epoch = UUID()
        let hostInbound = await gateway.attachViewer(viewerID: "v-sat", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            if hostSaturated.get() {
                if case .close = msg.operation {
                    hostRejectedCloses.increment()
                }
                return false
            }
            await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await proxy.attachRemoteSession(epoch: epoch, authorized: true) { msg, _ in
            if proxySaturated.get() {
                if case .close = msg.operation {
                    proxyRejectedCloses.increment()
                }
                return false
            }
            return hostInbound.enqueue(msg)
        }
        await gateway.publishPolicyUpdate(viewerID: "v-sat")

        // Case A: Host A -> Host B Relay queue saturated (rejects .windowUpdate, .data AND .close(.reset)),
        // then recovers after >= 2 close rejections -> BOTH sides release stream & flow credits cleanly!
        let conn1 = try await openAuthenticatedHTTPConnectSocket(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        defer { conn1.cancel() }
        let warmup = try await echoPayload(Data(repeating: 0x31, count: 4_096), over: conn1)
        #expect(warmup.count == 4_096)

        hostSaturated.set(true)
        try await EgressConnectionIO.sendAll(Data(repeating: 0x44, count: 64 * 1_024), on: conn1)

        // Wait until at least 2 `.close` attempts from Host A were genuinely rejected by the saturated queue.
        for _ in 0..<100 where hostRejectedCloses.value < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(hostRejectedCloses.value >= 2)

        // Relay queue recovers -> retried `.close(.reset)` delivers to LocalEgressProxy!
        hostSaturated.set(false)
        for _ in 0..<100 {
            let h = await gateway.diagnostics(for: "v-sat")
            let p = await proxy.diagnostics()
            if h?.activeStreams == 0, p.activeStreams == 0, h?.pairUnackedPeerBytes == 0, p.pairUnackedPeerBytes == 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let hostDiagA = await gateway.diagnostics(for: "v-sat")
        let proxyDiagA = await proxy.diagnostics()
        #expect(hostDiagA?.activeStreams == 0)
        #expect(hostDiagA?.pairUnackedPeerBytes == 0)
        #expect(hostDiagA?.pairInFlightMessages == 0)
        #expect(proxyDiagA.activeStreams == 0)
        #expect(proxyDiagA.pairUnackedPeerBytes == 0)
        #expect(proxyDiagA.pairInFlightMessages == 0)

        // Case B: Host B -> Host A Relay queue saturated (rejects .data AND .close(.reset)),
        // then recovers after >= 2 close rejections -> BOTH sides release stream & flow credits cleanly!
        let conn2 = try await openAuthenticatedHTTPConnectSocket(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        defer { conn2.cancel() }
        proxySaturated.set(true)
        try await EgressConnectionIO.sendAll(Data(repeating: 0x55, count: 8_192), on: conn2)

        for _ in 0..<100 where proxyRejectedCloses.value < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(proxyRejectedCloses.value >= 2)

        proxySaturated.set(false)
        for _ in 0..<100 {
            let h = await gateway.diagnostics(for: "v-sat")
            let p = await proxy.diagnostics()
            if h?.activeStreams == 0, p.activeStreams == 0, h?.pairUnackedPeerBytes == 0, p.pairUnackedPeerBytes == 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let hostDiagB = await gateway.diagnostics(for: "v-sat")
        let proxyDiagB = await proxy.diagnostics()
        #expect(hostDiagB?.activeStreams == 0)
        #expect(hostDiagB?.pairUnackedPeerBytes == 0)
        #expect(hostDiagB?.pairInFlightMessages == 0)
        #expect(proxyDiagB.activeStreams == 0)
        #expect(proxyDiagB.pairUnackedPeerBytes == 0)
        #expect(proxyDiagB.pairInFlightMessages == 0)
    }

    @Test("Review #9 (Round 2): Typing a conflicting port on Host B, toggling OFF, and toggling ON discards stale draft and re-enables cleanly")
    @MainActor
    func settingsManualPortConflictToggleOffRecoversCleanly() async throws {
        let settings = withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            AppSettings()
        }
        let host1 = PairedHost(id: "h-1", hostName: "Host One", username: "u", partnerPublicKey: "k1", partnerPublicKeyId: "id1")
        let host2 = PairedHost(id: "h-2", hostName: "Host Two", username: "u", partnerPublicKey: "k2", partnerPublicKeyId: "id2")
        settings.addHostPairing(host1)
        settings.addHostPairing(host2)

        let manager = withDependencies {
            $0[SecretsService.self] = .inMemory()
        } operation: {
            LocalEgressProxyManager()
        }
        manager.configure(settings: settings, viewerConnectionManager: nil, onActivePortsChanged: { _ in })
        defer { Task { await manager.stopAll() } }

        // Allocate two distinct free ports so tests never collide with developer ports.
        let p1Probe = LocalEgressProxy(hostID: "p1", port: 0, password: "p")
        let p1 = try await p1Probe.start()
        let p2Probe = LocalEgressProxy(hostID: "p2", port: 0, password: "p")
        let p2 = try await p2Probe.start()
        await p1Probe.stop()
        await p2Probe.stop()

        // Step 1: Both hosts enabled on distinct ports.
        settings.setLocalEgressProxyConfig(LocalEgressProxyConfig(enabled: true, port: p1), for: host1.id)
        settings.setLocalEgressProxyConfig(LocalEgressProxyConfig(enabled: true, port: p2), for: host2.id)
        await manager.reconcileAll()
        #expect(manager.status(for: host1.id).boundPort == p1)
        #expect(manager.status(for: host2.id).boundPort == p2)

        // Step 2: In Host 2, user enters Host 1's port -> Apply rejects with conflict error.
        var host2State = LocalEgressPortDraftState()
        host2State.syncIfUninitialized(activePort: p2)
        host2State.editDraft("\(p1)")
        #expect(host2State.applyDraft(hostID: host2.id, settings: settings) == false)
        #expect(host2State.validationError?.contains("\(p1)") == true)
        #expect(host2State.hasEditedDraft == true)

        // Step 3: User toggles Host 2 OFF -> stale conflicting draft is discarded!
        let activeBeforeOff = settings.localEgressProxyConfig(for: host2.id)?.port ?? p2
        #expect(host2State.setEnabled(false, hostID: host2.id, activePort: activeBeforeOff, settings: settings) == true)
        #expect(host2State.hasEditedDraft == false)
        #expect(host2State.validationError == nil)
        #expect(host2State.draft == "\(p2)")
        await manager.reconcileAll()
        #expect(manager.status(for: host1.id).isListening == true)
        #expect(manager.status(for: host2.id).isListening == false)

        // Step 4: User toggles Host 2 ON -> MUST succeed cleanly without getting wedged!
        let activeBeforeOn = settings.localEgressProxyConfig(for: host2.id)?.port ?? p2
        #expect(host2State.setEnabled(true, hostID: host2.id, activePort: activeBeforeOn, settings: settings) == true)
        #expect(host2State.validationError == nil)
        await manager.reconcileAll()
        #expect(manager.status(for: host1.id).isListening == true)
        #expect(manager.status(for: host1.id).boundPort == p1)
        #expect(manager.status(for: host2.id).isListening == true)
        #expect(manager.status(for: host2.id).boundPort == p2)

        // Also verify typing conflicting draft WITHOUT clicking Apply, then toggling OFF -> ON.
        host2State.editDraft("\(p1)")
        #expect(host2State.setEnabled(false, hostID: host2.id, activePort: p2, settings: settings) == true)
        #expect(host2State.setEnabled(true, hostID: host2.id, activePort: p2, settings: settings) == true)
        #expect(host2State.validationError == nil)
    }

    @Test("Review #10: Remote openAck(.unauthorized) maps consistently to HTTP 503 and SOCKS5 0x04")
    func remoteUnauthorizedMapsTo503AndSocks0x04() async throws {
        let password = "unauth-code-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.unauthcode")
        let proxy = LocalEgressProxy(hostID: "host-u", port: 0, username: "ctrlx", password: password)
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }

        let epoch = UUID()
        // Local proxy still thinks authorized == true, while remote immediately rejects with `.unauthorized`.
        _ = await proxy.attachRemoteSession(epoch: epoch, authorized: true) { msg, msgEpoch in
            if case let .open(streamID, _, _, _) = msg.operation {
                Task {
                    await proxy.enqueueRemoteInbound(
                        epoch: msgEpoch,
                        message: EgressTunnelMessage(.openAck(streamID: streamID, accepted: false, initialWindowBytes: 0, rejectReason: .unauthorized))
                    )
                }
            }
            return true
        }

        let httpReply = try await rawHTTPConnect(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        #expect(httpReply.statusLine.contains("503"))

        let socksReply = try await rawSOCKS5Connect(port: port, host: "api.openai.com", targetPort: 443, username: "ctrlx", password: password, queue: testQueue)
        #expect(socksReply.replyCode == 0x04)
    }

    @Test("Review #13 (Round 2): Full production stack (HostTerminalConnection + ViewerConnectionManager + LocalEgressProxyManager) negotiates v2/CXP3, tunnels HTTP/SOCKS5, cleans up active+pending+draining streams < 200 ms on revocation/epoch replacement/disconnect, and never downgrades on legacy peer")
    @MainActor
    func connectedWebSocketFullStackAndNoLegacyDowngrade() async throws {
        VersionOverrideLease.acquire("3.1.61")
        defer { VersionOverrideLease.release() }

        let inMemorySecrets = SecretsService.inMemory()
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = inMemorySecrets
            $0[RelayCredentials.self] = .inMemory()
        } operation: {
            let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.wsstack")
            let echoServer = try await LoopbackEchoServer.start()
            defer { Task { await echoServer.stop() } }

            let relayV2 = try await LoopbackRelayBridge.start(advertiseTransportV2: true)
            defer { relayV2.stop() }

            // Initialize real production ViewerConnectionManager first so Host A trusts its exact key pair.
            let viewerConnectionManager = try await ViewerConnectionManager()
            let viewerKey = try #require(try inMemorySecrets.loadKeyPair())
            let hostKey = StoredKeyPair.generateNew()
            let hostE2EE = E2EEService(keyPair: hostKey)

            let settings = AppSettings()
            let pairID = "ws-egress-pair"
            settings.addPairing(PairedViewer(
                id: pairID,
                deviceName: "Compute Mac",
                partnerPublicKey: viewerKey.publicKeyData.base64EncodedString(),
                partnerPublicKeyId: viewerKey.keyId,
                supportsEgressClient: true,
                pairingOrigin: .standard
            ))
            #expect(settings.setViewerEgressAuthorized(true, for: pairID))

            let hostPairing = PairedHost(
                id: pairID,
                hostName: "Gateway Mac",
                username: "tester",
                partnerPublicKey: hostKey.publicKeyData.base64EncodedString(),
                partnerPublicKeyId: hostKey.keyId
            )
            settings.addHostPairing(hostPairing)

            // Programmable gateway dialer supporting active (`api.openai.com`),
            // pending dial (`pending.openai.com`), and draining (`drain.openai.com`) streams.
            let pendingDialGateBox = GateRefBox(AsyncGate())
            let pendingDialEnteredBox = GateRefBox(AsyncGate())
            let latestDrainStreamBox = DrainStreamBox()
            let gateway = HostEgressGateway(
                policy: EgressGatewayPolicy(upstreamMode: .direct),
                dnsResolver: { host, _ in
                    if host == "pending.openai.com" {
                        return .success(["142.250.190.51"])
                    }
                    if host == "drain.openai.com" {
                        return .success(["142.250.190.52"])
                    }
                    return .success(["142.250.190.46"])
                },
                dialer: { plan in
                    if case let .directPinnedIP(ip, _) = plan {
                        if ip == "142.250.190.51" {
                            await pendingDialEnteredBox.get().open()
                            await pendingDialGateBox.get().wait()
                        } else if ip == "142.250.190.52" {
                            let stream = SlowDrainSinkStream(pauseAfterBytes: 1_024)
                            latestDrainStreamBox.set(stream)
                            return stream
                        }
                    }
                    return try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
                }
            )
            defer { Task { await gateway.shutdownAll() } }

            // Wire Host A with production `HostTerminalConnection` off-MainActor fast path!
            let tmux = TmuxService(tmuxPath: "/must/not/run")
            let controls = TmuxControlClientManager(tmuxPath: "/must/not/run")
            let panes = PaneStreamManager(tmuxService: tmux, controlClientManager: controls)
            let connections = HostTerminalConnections()
            let streams = TerminalStreamService(streamSender: connections, paneStreamManager: panes)

            let hostViewer = try ConnectedViewer(
                pairedViewer: #require(settings.getPairing(id: pairID)),
                e2eeService: hostE2EE
            )
            hostViewer.configureTerminalRuntime(streams, executor: TmuxCommandExecutor(tmuxService: tmux), connections: connections)
            hostViewer.configureEgressGateway(gateway) { pubKey, pubKeyID in
                guard let v = settings.getPairing(id: pairID), v.isEgressAuthorized else { return false }
                return v.partnerPublicKey == pubKey && v.partnerPublicKeyId == pubKeyID
            }
            hostViewer.onEgressClientCapabilityReceived = { supported, pubKey, pubKeyID in
                settings.recordEgressClientCapability(supported, pairID: pairID, publicKey: pubKey, keyID: pubKeyID)
            }

            let hostUnavailableObserved = InstantBox()
            hostViewer.onViewerUnavailable = {
                hostUnavailableObserved.recordNow()
            }

            // Wire Host B with production `LocalEgressProxyManager` + `ViewerConnectionManager`.
            let localProxyManager = LocalEgressProxyManager()
            localProxyManager.configure(settings: settings, viewerConnectionManager: viewerConnectionManager, onActivePortsChanged: { _ in })

            let viewerRevokeObserved = InstantBox()
            let viewerResetObserved = InstantBox()
            viewerConnectionManager.onEgressTunnelMessage = { hostID, message, epoch in
                localProxyManager.handleInboundTunnelMessage(hostID: hostID, message: message, epoch: epoch)
            }
            viewerConnectionManager.onEgressSessionReset = { hostID, newEpoch in
                viewerResetObserved.recordNow()
                localProxyManager.handleRemoteSessionReset(hostID: hostID, newEpoch: newEpoch)
            }
            viewerConnectionManager.onEgressAuthorizationChanged = { hostID, authorized in
                if !authorized {
                    viewerRevokeObserved.recordNow()
                }
                localProxyManager.handleAuthorizationChanged(hostID: hostID, authorized: authorized)
            }

            // Allocate an unused port and start LocalEgressProxyManager via settings + reconcileAll().
            let portProbe = LocalEgressProxy(hostID: "probe-ws", port: 0, password: "p")
            let localPort = try await portProbe.start()
            await portProbe.stop()
            settings.setLocalEgressProxyConfig(LocalEgressProxyConfig(enabled: true, port: localPort), for: pairID)
            await localProxyManager.reconcileAll()
            #expect(localProxyManager.status(for: pairID).isListening == true)
            let localPassword = try #require(try await inMemorySecrets.loadSecret(LocalEgressProxyManager.keychainAccount(for: pairID)))

            defer {
                Task {
                    await localProxyManager.stopAll()
                    await hostViewer.disconnect()
                    await viewerConnectionManager.disconnect(from: pairID)
                }
            }

            let wsURL = try #require(URL(string: "ws://127.0.0.1:\(relayV2.port)"))
            await hostViewer.connect(
                serverURL: wsURL,
                deviceId: "host-dev",
                deviceName: "Gateway Mac",
                username: "tester",
                publicKey: hostKey.publicKeyData.base64EncodedString(),
                publicKeyId: hostKey.keyId
            )
            await viewerConnectionManager.connect(
                to: hostPairing,
                serverURL: wsURL,
                deviceId: "viewer-dev",
                deviceName: "Compute Mac"
            )
            let viewerClient = try #require(viewerConnectionManager.connection(for: pairID)?.relayClient)

            // Wait for full real handshake + v2 + CXP3 + policyUpdate(authorized: true).
            for _ in 0..<200 {
                let proxyDiag = await localProxyManager.proxyDiagnostics(for: pairID)
                if viewerClient.canUseEgressTunnelTransport, viewerClient.hostEgressAuthorized, hostViewer.canUseEgressTunnelTransport, proxyDiag?.isAuthorized == true {
                    break
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            #expect(hostViewer.canUseEgressTunnelTransport == true)
            #expect(viewerClient.canUseEgressTunnelTransport == true)
            #expect(viewerClient.hostEgressAuthorized == true)
            #expect(await localProxyManager.proxyDiagnostics(for: pairID)?.isAuthorized == true)

            // 1. Tunnel real HTTP CONNECT & SOCKS5 traffic through HostTerminalConnection + LocalEgressProxyManager!
            let httpPayload = Data("real-ws-v2-http-connect-payload".utf8)
            let httpResult = try await httpConnectEcho(port: localPort, target: "api.openai.com:443", auth: "ctrlx:\(localPassword)", payload: httpPayload, queue: testQueue)
            #expect(httpResult == httpPayload)

            let socksPayload = Data("real-ws-v2-socks5-payload".utf8)
            let socksResult = try await socks5Echo(port: localPort, host: "chatgpt.com", targetPort: 443, username: "ctrlx", password: localPassword, payload: socksPayload, queue: testQueue)
            #expect(socksResult == socksPayload)

            // 2. Live Revocation < 200 ms from EACH side's observation point, covering active + pending dial + draining stream!
            let activeRevokeConn = try await openAuthenticatedHTTPConnectSocket(port: localPort, target: "api.openai.com:443", auth: "ctrlx:\(localPassword)", queue: testQueue)
            defer { activeRevokeConn.cancel() }
            let drainRevokeConn = try await openAuthenticatedHTTPConnectSocket(port: localPort, target: "drain.openai.com:443", auth: "ctrlx:\(localPassword)", queue: testQueue)
            defer { drainRevokeConn.cancel() }
            // Send large payload + EOF to enter Host A's drainingStreams while drainSink is paused.
            try await EgressConnectionIO.sendAll(Data(repeating: 0xAA, count: 64 * 1_024), on: drainRevokeConn)
            await EgressConnectionIO.sendEOF(on: drainRevokeConn)

            let pendingRevokeTask = Task {
                try? await rawHTTPConnect(port: localPort, target: "pending.openai.com:443", auth: "ctrlx:\(localPassword)", queue: testQueue)
            }
            try await pendingDialEnteredBox.get().wait(timeout: .seconds(5))
            for _ in 0..<80 {
                let diag = await gateway.diagnostics(for: pairID)
                if diag?.activeStreams == 1, diag?.pendingDials == 1, (diag?.drainingStreams ?? 0) >= 1 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            let preRevokeHost = await gateway.diagnostics(for: pairID)
            #expect(preRevokeHost?.activeStreams == 1)
            #expect(preRevokeHost?.pendingDials == 1)
            #expect((preRevokeHost?.drainingStreams ?? 0) >= 1)

            viewerRevokeObserved.clear()
            let hostRevokeStart = ContinuousClock.now
            #expect(settings.setViewerEgressAuthorized(false, for: pairID))
            await hostViewer.refreshEgressAuthorization()
            for _ in 0..<100 {
                let diag = await gateway.diagnostics(for: pairID)
                if diag?.activeStreams == 0, diag?.pendingDials == 0, diag?.drainingStreams == 0 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
            let hostRevokeElapsed = hostRevokeStart.duration(to: .now)
            #expect(hostRevokeElapsed < .milliseconds(200))

            for _ in 0..<200 where viewerRevokeObserved.get() == nil {
                try? await Task.sleep(for: .milliseconds(5))
            }
            let viewerRevokeStart = try #require(viewerRevokeObserved.get())
            for _ in 0..<100 {
                let diag = await localProxyManager.proxyDiagnostics(for: pairID)
                if diag?.activeStreams == 0, diag?.pendingOpens == 0, diag?.drainingStreams == 0 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
            let viewerRevokeElapsed = viewerRevokeStart.duration(to: .now)
            #expect(viewerRevokeElapsed < .milliseconds(200))
            await pendingDialGateBox.get().open()
            _ = await pendingRevokeTask.value
            #expect(viewerClient.hostEgressAuthorized == false)
            #expect(await gateway.diagnostics(for: pairID)?.activeStreams == 0)
            #expect(await gateway.diagnostics(for: pairID)?.pendingDials == 0)
            #expect(await gateway.diagnostics(for: pairID)?.drainingStreams == 0)
            #expect(await localProxyManager.proxyDiagnostics(for: pairID)?.activeStreams == 0)
            #expect(await localProxyManager.proxyDiagnostics(for: pairID)?.pendingOpens == 0)
            #expect(await localProxyManager.proxyDiagnostics(for: pairID)?.drainingStreams == 0)

            // 3. Re-authorize live, then verify REAL EPOCH REPLACEMENT (reconnect) cleans up active + pending + draining
            //    in < 200 ms from each side's observation point and recovers traffic cleanly on the new epoch!
            pendingDialGateBox.set(AsyncGate())
            pendingDialEnteredBox.set(AsyncGate())
            #expect(settings.setViewerEgressAuthorized(true, for: pairID))
            await hostViewer.refreshEgressAuthorization()
            for _ in 0..<150 {
                let diag = await localProxyManager.proxyDiagnostics(for: pairID)
                if viewerClient.hostEgressAuthorized, diag?.isAuthorized == true {
                    break
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            let epoch1 = viewerClient.currentHostConnectionEpoch

            let epochActiveConn = try await openAuthenticatedHTTPConnectSocket(port: localPort, target: "api.openai.com:443", auth: "ctrlx:\(localPassword)", queue: testQueue)
            defer { epochActiveConn.cancel() }
            let epochDrainConn = try await openAuthenticatedHTTPConnectSocket(port: localPort, target: "drain.openai.com:443", auth: "ctrlx:\(localPassword)", queue: testQueue)
            defer { epochDrainConn.cancel() }
            try await EgressConnectionIO.sendAll(Data(repeating: 0xBB, count: 64 * 1_024), on: epochDrainConn)
            await EgressConnectionIO.sendEOF(on: epochDrainConn)
            let epochPendingTask = Task {
                try? await rawHTTPConnect(port: localPort, target: "pending.openai.com:443", auth: "ctrlx:\(localPassword)", queue: testQueue)
            }
            try await pendingDialEnteredBox.get().wait(timeout: .seconds(5))
            for _ in 0..<80 {
                let diag = await gateway.diagnostics(for: pairID)
                if diag?.activeStreams == 1, diag?.pendingDials == 1, (diag?.drainingStreams ?? 0) >= 1 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            let preEpochHost = await gateway.diagnostics(for: pairID)
            #expect(preEpochHost?.activeStreams == 1)
            #expect(preEpochHost?.pendingDials == 1)
            #expect((preEpochHost?.drainingStreams ?? 0) >= 1)

            viewerResetObserved.clear()
            hostUnavailableObserved.clear()
            let viewerDisconnectedSentAt = InstantBox()
            relayV2.setOnViewerDisconnectedSentToHost {
                viewerDisconnectedSentAt.recordNow()
            }
            let reconnectTask = Task {
                await viewerConnectionManager.reconnect(
                    to: hostPairing,
                    serverURL: wsURL,
                    deviceId: "viewer-dev",
                    deviceName: "Compute Mac"
                )
            }

            // Measure Host B cleanup strictly from its observation of `onEgressSessionReset`.
            for _ in 0..<200 where viewerResetObserved.get() == nil {
                try? await Task.sleep(for: .milliseconds(5))
            }
            let viewerEpochResetStart = try #require(viewerResetObserved.get())
            for _ in 0..<100 {
                let diag = await localProxyManager.proxyDiagnostics(for: pairID)
                if diag?.activeStreams == 0, diag?.pendingOpens == 0, diag?.drainingStreams == 0 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
            #expect(viewerEpochResetStart.duration(to: .now) < .milliseconds(200))

            // Measure Host A cleanup starting BEFORE `suspendTerminal()` runs (from the instant
            // Relay dispatches `.viewerDisconnected` to Host A), waiting for BOTH gateway removal
            // AND actual underlying draining socket closure (Review #13).
            let epochDrainStream = try #require(latestDrainStreamBox.get())
            for _ in 0..<200 where viewerDisconnectedSentAt.get() == nil {
                try? await Task.sleep(for: .milliseconds(2))
            }
            let hostEpochResetStart = try #require(viewerDisconnectedSentAt.get())
            for _ in 0..<100 {
                let diag = await gateway.diagnostics(for: pairID)
                let closed = await epochDrainStream.wasClosed
                if closed, diag == nil || (diag?.activeStreams == 0 && diag?.pendingDials == 0 && diag?.drainingStreams == 0) {
                    break
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
            #expect(await epochDrainStream.wasClosed == true)
            #expect(hostEpochResetStart.duration(to: .now) < .milliseconds(200))
            relayV2.setOnViewerDisconnectedSentToHost(nil)

            await pendingDialGateBox.get().open()
            _ = await epochPendingTask.value
            await reconnectTask.value

            // Wait for the brand-new epoch to finish handshake + authorization and verify traffic recovers!
            for _ in 0..<200 {
                let diag = await localProxyManager.proxyDiagnostics(for: pairID)
                if
                    viewerClient.currentHostConnectionEpoch != epoch1,
                    viewerClient.canUseEgressTunnelTransport,
                    viewerClient.hostEgressAuthorized,
                    hostViewer.canUseEgressTunnelTransport,
                    diag?.isAuthorized == true {
                    break
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            #expect(viewerClient.currentHostConnectionEpoch != epoch1)
            let postEpochPayload = Data("post-epoch-replacement-ok".utf8)
            let postEpochEcho = try await httpConnectEcho(port: localPort, target: "api.openai.com:443", auth: "ctrlx:\(localPassword)", payload: postEpochPayload, queue: testQueue)
            #expect(postEpochEcho == postEpochPayload)

            // 4. Real Host disconnect: measure cleanup < 200 ms from EACH side's observation point!
            pendingDialGateBox.set(AsyncGate())
            pendingDialEnteredBox.set(AsyncGate())
            let liveConn = try await openAuthenticatedHTTPConnectSocket(port: localPort, target: "api.openai.com:443", auth: "ctrlx:\(localPassword)", queue: testQueue)
            defer { liveConn.cancel() }
            let disconnectPendingTask = Task {
                try? await rawHTTPConnect(port: localPort, target: "pending.openai.com:443", auth: "ctrlx:\(localPassword)", queue: testQueue)
            }
            try await pendingDialEnteredBox.get().wait(timeout: .seconds(5))
            #expect(await localProxyManager.proxyDiagnostics(for: pairID)?.activeStreams == 1)
            #expect(await localProxyManager.proxyDiagnostics(for: pairID)?.pendingOpens == 1)

            viewerResetObserved.clear()
            let hostDisconnectStart = ContinuousClock.now
            await hostViewer.disconnect()
            for _ in 0..<100 where await gateway.diagnostics(for: pairID) != nil {
                try? await Task.sleep(for: .milliseconds(2))
            }
            let hostDisconnectElapsed = hostDisconnectStart.duration(to: .now)
            #expect(await gateway.diagnostics(for: pairID) == nil)
            #expect(hostDisconnectElapsed < .milliseconds(200))

            for _ in 0..<200 where viewerResetObserved.get() == nil {
                try? await Task.sleep(for: .milliseconds(5))
            }
            let viewerDisconnectStart = try #require(viewerResetObserved.get())
            for _ in 0..<100 {
                let diag = await localProxyManager.proxyDiagnostics(for: pairID)
                if diag?.activeStreams == 0, diag?.pendingOpens == 0, diag?.drainingStreams == 0 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
            let viewerDisconnectElapsed = viewerDisconnectStart.duration(to: .now)
            #expect(viewerDisconnectElapsed < .milliseconds(200))
            await pendingDialGateBox.get().open()
            _ = await disconnectPendingTask.value
            #expect(await localProxyManager.proxyDiagnostics(for: pairID)?.activeStreams == 0)
            #expect(await localProxyManager.proxyDiagnostics(for: pairID)?.pendingOpens == 0)
            #expect(await localProxyManager.proxyDiagnostics(for: pairID)?.drainingStreams == 0)

            // Part B: Connected LEGACY Relay (v2 NOT advertised) -> BOTH ends connected via E2EE,
            // yet MUST refuse `.egressTunnel` and NEVER downgrade to legacy JSON!
            let relayLegacy = try await LoopbackRelayBridge.start(advertiseTransportV2: false)
            defer { relayLegacy.stop() }

            let legacyHost = try ConnectedViewer(
                pairedViewer: #require(settings.getPairing(id: pairID)),
                e2eeService: E2EEService(keyPair: hostKey)
            )
            let legacyViewer = ViewerRelayClient()
            defer {
                Task {
                    await legacyHost.disconnect()
                    await legacyViewer.disconnect()
                }
            }

            let legacyURL = try #require(URL(string: "ws://127.0.0.1:\(relayLegacy.port)"))
            await legacyHost.connect(
                serverURL: legacyURL,
                deviceId: "host-legacy",
                deviceName: "Legacy Host",
                username: "tester",
                publicKey: hostKey.publicKeyData.base64EncodedString(),
                publicKeyId: hostKey.keyId
            )
            await legacyViewer.connect(
                serverURL: legacyURL,
                pairId: pairID,
                deviceId: "viewer-legacy",
                deviceName: "Legacy Viewer",
                publicKey: viewerKey.publicKeyData.base64EncodedString(),
                publicKeyId: viewerKey.keyId,
                e2eeService: E2EEService(keyPair: viewerKey),
                partnerPublicKey: hostKey.publicKeyData.base64EncodedString(),
                partnerPublicKeyId: hostKey.keyId
            )

            for _ in 0..<200 where !(legacyViewer.isHostConnected && legacyHost.isViewerConnected) {
                try? await Task.sleep(for: .milliseconds(25))
            }
            #expect(legacyViewer.isHostConnected == true)
            #expect(legacyHost.isViewerConnected == true)
            #expect(legacyViewer.canUseEgressTunnelTransport == false)
            #expect(legacyHost.canUseEgressTunnelTransport == false)

            let framesBefore = relayLegacy.forwardedTextCount
            let downgradedSend = await legacyViewer.sendEgressTunnel(
                EgressTunnelMessage(.open(streamID: 1, host: "chatgpt.com", port: 443, initialWindowBytes: 65_536)),
                expectedHostConnectionEpoch: legacyViewer.currentHostConnectionEpoch
            )
            #expect(downgradedSend == false)
            try? await Task.sleep(for: .milliseconds(30))
            #expect(relayLegacy.forwardedTextCount == framesBefore)
        }
    }

    @Test("Review #3 (Round 3): Interleaving EOF close with revocation/reset never misses socket cleanup or leaves 5s drain task on Host A or Host B")
    func eofDrainInterleavedWithRevocationClosesSocketImmediately() async throws {
        // Part A: HostEgressGateway concurrent `.close(.eof)` + revocation / reset across repeated trials.
        for trial in 0..<12 {
            let slowStream = SlowDrainSinkStream(pauseAfterBytes: 1_024)
            let collector = MessageCollector()
            let gateway = HostEgressGateway(
                policy: EgressGatewayPolicy(upstreamMode: .direct),
                dnsResolver: { _, _ in .success(["142.250.190.46"]) },
                dialer: { _ in slowStream }
            )
            let epoch = UUID()
            let inbound = await gateway.attachViewer(viewerID: "v-race-\(trial)", epoch: epoch, authorized: true) { msg, _ in
                collector.append(msg)
                return true
            }
            #expect(inbound.enqueue(EgressTunnelMessage(.open(streamID: 1, host: "api.openai.com", port: 443, initialWindowBytes: 262_144))))
            #expect(await collector.waitForOpenAck(streamID: 1)?.accepted == true)

            #expect(inbound.enqueue(EgressTunnelMessage(.data(streamID: 1, payload: Data(repeating: 0x33, count: 24 * 1_024)))))
            for _ in 0..<80 where await !slowStream.isPaused {
                try? await Task.sleep(for: .milliseconds(2))
            }
            #expect(await slowStream.isPaused)

            // Fire `.eof` and revocation/reset concurrently so actor reentrancy around `flow.closeStream` is stressed.
            let start = ContinuousClock.now
            #expect(inbound.enqueue(EgressTunnelMessage(.close(streamID: 1, reason: .eof))))
            if trial.isMultiple(of: 2) {
                await gateway.setViewerAuthorization(viewerID: "v-race-\(trial)", authorized: false)
            } else {
                await gateway.resetViewer(viewerID: "v-race-\(trial)", expectedEpoch: epoch)
            }

            for _ in 0..<100 where await !slowStream.wasClosed {
                try? await Task.sleep(for: .milliseconds(2))
            }
            let elapsed = start.duration(to: .now)
            #expect(elapsed < .milliseconds(200))
            #expect(await slowStream.wasClosed == true)
            let diag = await gateway.diagnostics(for: "v-race-\(trial)")
            #expect((diag?.activeStreams ?? 0) == 0)
            #expect((diag?.drainingStreams ?? 0) == 0)
            await gateway.shutdownAll()
        }

        // Part B: LocalEgressProxy concurrent `.close(.eof)` + policyUpdate(false)/resetRemoteSession with paused loopback TCP reader.
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.eofrevoke.proxy")
        let password = "eof-revoke-proxy-secret"
        for trial in 0..<8 {
            let proxy = LocalEgressProxy(hostID: "host-eof-race-\(trial)", port: 0, username: "ctrlx", password: password)
            let port = try await proxy.start()
            let epoch = UUID()
            _ = await proxy.attachRemoteSession(epoch: epoch, authorized: true) { msg, msgEpoch in
                if case let .open(streamID, _, _, _) = msg.operation {
                    Task {
                        await proxy.enqueueRemoteInbound(
                            epoch: msgEpoch,
                            message: EgressTunnelMessage(.openAck(streamID: streamID, accepted: true, initialWindowBytes: 262_144, rejectReason: nil))
                        )
                    }
                }
                return true
            }

            let conn = try await openAuthenticatedHTTPConnectSocket(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
            defer { conn.cancel() }
            for _ in 0..<80 where await proxy.diagnostics().activeStreams != 1 {
                try? await Task.sleep(for: .milliseconds(2))
            }

            // Fill local write channel (> macOS loopback buffer) while client is paused, then race `.eof` vs revocation/reset.
            for i in 0..<24 {
                await proxy.enqueueRemoteInbound(epoch: epoch, message: EgressTunnelMessage(.data(streamID: 1, payload: Data(repeating: UInt8(0x40 + i), count: 32 * 1_024))))
            }
            let start = ContinuousClock.now
            await proxy.enqueueRemoteInbound(epoch: epoch, message: EgressTunnelMessage(.close(streamID: 1, reason: .eof)))
            if trial.isMultiple(of: 2) {
                await proxy.enqueueRemoteInbound(epoch: epoch, message: EgressTunnelMessage(.policyUpdate(authorized: false)))
            } else {
                await proxy.resetRemoteSession()
            }

            for _ in 0..<100 {
                let diag = await proxy.diagnostics()
                if diag.activeStreams == 0, diag.drainingStreams == 0 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
            let elapsed = start.duration(to: .now)
            #expect(elapsed < .milliseconds(200))
            let diag = await proxy.diagnostics()
            #expect(diag.activeStreams == 0)
            #expect(diag.drainingStreams == 0)
            await proxy.stop()
        }
    }

    @Test("Review #8 (Round 3): Sustained Relay saturation past 25 rejections preserves unrelated healthy streams and recovers .close, .policyUpdate, and proxy.stop()")
    func sustainedRelaySaturationBeyondOldRetryLimitPreservesHealthyStreamAndRecoversCloseStopAndPolicyUpdate() async throws {
        let password = "sustained-sat-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.sustainedsat")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        let hostSaturated = ToggleBox(false)
        let proxySaturated = ToggleBox(false)
        let hostRejectedCloses = CounterBox()
        let hostRejectedPolicyUpdates = CounterBox()
        let proxyRejectedCloses = CounterBox()

        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            controlRetryBackoffsMilliseconds: [5, 5, 10, 10],
            sustainedControlRetryIntervalMilliseconds: 10,
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        let sharedSequence = EgressStreamIDSequence()
        let proxy = LocalEgressProxy(
            hostID: "host-sustained",
            port: 0,
            username: "ctrlx",
            password: password,
            streamIDSequence: sharedSequence,
            controlRetryBackoffsMilliseconds: [5, 5, 10, 10],
            sustainedControlRetryIntervalMilliseconds: 10
        )
        let port = try await proxy.start()
        defer {
            Task {
                await proxy.stop()
                await gateway.shutdownAll()
            }
        }

        let activeProxy = ProxyRouterBox(proxy)
        let epoch = UUID()
        let hostInbound = await gateway.attachViewer(viewerID: "v-sustained", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            if hostSaturated.get() {
                switch msg.operation {
                case .close:
                    hostRejectedCloses.increment()
                case .policyUpdate:
                    hostRejectedPolicyUpdates.increment()
                default:
                    break
                }
                return false
            }
            await activeProxy.forward(epoch: msgEpoch, message: msg)
            return true
        }
        let epochAlive = ToggleBox(true)
        _ = await proxy.attachRemoteSession(
            epoch: epoch,
            authorized: true,
            isEpochCurrent: { _ in epochAlive.get() }
        ) { msg, _ in
            if proxySaturated.get() {
                if case .close = msg.operation {
                    proxyRejectedCloses.increment()
                }
                return false
            }
            return hostInbound.enqueue(msg)
        }
        await gateway.publishPolicyUpdate(viewerID: "v-sustained")

        // Part A: Open TWO streams (stream 1 & stream 2). Saturate Host A -> Host B for > 25 close rejections
        // (strictly beyond the old 4+16 exhaustion cliff). Stream 2 MUST stay healthy & usable after recovery!
        let conn1 = try await openAuthenticatedHTTPConnectSocket(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        defer { conn1.cancel() }
        let conn2 = try await openAuthenticatedHTTPConnectSocket(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        defer { conn2.cancel() }
        #expect(try await echoPayload(Data("s1-warm".utf8), over: conn1) == Data("s1-warm".utf8))
        #expect(try await echoPayload(Data("s2-warm".utf8), over: conn2) == Data("s2-warm".utf8))

        hostSaturated.set(true)
        try await EgressConnectionIO.sendAll(Data(repeating: 0x41, count: 64 * 1_024), on: conn1)

        for _ in 0..<200 where hostRejectedCloses.value < 25 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(hostRejectedCloses.value >= 25)
        // Stream 2 MUST NOT have been torn down by stream 1's prolonged close saturation!
        #expect(await gateway.diagnostics(for: "v-sustained")?.activeStreams == 1)

        // Recover queue: stream 1's `.close` delivers to Host B, freeing stream 1 & credits while stream 2 keeps echoing!
        hostSaturated.set(false)
        for _ in 0..<100 {
            let h = await gateway.diagnostics(for: "v-sustained")
            let p = await proxy.diagnostics()
            if h?.activeStreams == 1, p.activeStreams == 1, h?.pairUnackedPeerBytes == 0, p.pairUnackedPeerBytes == 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gateway.diagnostics(for: "v-sustained")?.activeStreams == 1)
        #expect(await proxy.diagnostics().activeStreams == 1)
        #expect(await gateway.diagnostics(for: "v-sustained")?.pairUnackedPeerBytes == 0)
        #expect(await proxy.diagnostics().pairUnackedPeerBytes == 0)

        let postRecoveryPayload = Data("stream-2-survived-saturation".utf8)
        #expect(try await echoPayload(postRecoveryPayload, over: conn2) == postRecoveryPayload)

        // Part B: Revocation `.policyUpdate(authorized: false)` rejected >= 15 times during saturation recovers upon drain!
        hostSaturated.set(true)
        await gateway.setViewerAuthorization(viewerID: "v-sustained", authorized: false)
        for _ in 0..<200 where hostRejectedPolicyUpdates.value < 15 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(hostRejectedPolicyUpdates.value >= 15)

        hostSaturated.set(false)
        for _ in 0..<100 {
            let p = await proxy.diagnostics()
            let h = await gateway.diagnostics(for: "v-sustained")
            if !p.isAuthorized, p.activeStreams == 0, h?.activeStreams == 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await proxy.diagnostics().isAuthorized == false)
        #expect(await proxy.diagnostics().activeStreams == 0)
        #expect(await gateway.diagnostics(for: "v-sustained")?.activeStreams == 0)

        // Part C: `LocalEgressProxy.stop()` under sustained saturation (> 25 rejections) still delivers `.close`
        // once queue recovers while the Relay epoch remains alive!
        await gateway.setViewerAuthorization(viewerID: "v-sustained", authorized: true)
        for _ in 0..<80 where await !proxy.diagnostics().isAuthorized {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let conn3 = try await openAuthenticatedHTTPConnectSocket(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        defer { conn3.cancel() }
        #expect(await gateway.diagnostics(for: "v-sustained")?.activeStreams == 1)

        proxySaturated.set(true)
        await proxy.stop()

        for _ in 0..<200 where proxyRejectedCloses.value < 25 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(proxyRejectedCloses.value >= 25)
        #expect(await gateway.diagnostics(for: "v-sustained")?.activeStreams == 1)

        proxySaturated.set(false)
        for _ in 0..<100 where await gateway.diagnostics(for: "v-sustained")?.activeStreams != 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gateway.diagnostics(for: "v-sustained")?.activeStreams == 0)
        #expect(await gateway.diagnostics(for: "v-sustained")?.pairUnackedPeerBytes == 0)
        epochAlive.set(false)
    }

    @Test("Review #13 (Round 3): HostTerminalConnection disconnect resets HostEgressGateway in < 200 ms even when terminal stopStreams stalls for 300 ms")
    @MainActor
    func hostTerminalConnectionDisconnectResetsEgressUnder300msTerminalStopDelay() async throws {
        VersionOverrideLease.acquire("3.1.61")
        defer { VersionOverrideLease.release() }

        let inMemorySecrets = SecretsService.inMemory()
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = inMemorySecrets
            $0[RelayCredentials.self] = .inMemory()
        } operation: {
            let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.slowtermstop")
            let echoServer = try await LoopbackEchoServer.start()
            defer { Task { await echoServer.stop() } }
            let relay = try await LoopbackRelayBridge.start(advertiseTransportV2: true)
            defer { relay.stop() }

            let viewerConnectionManager = try await ViewerConnectionManager()
            let viewerKey = try #require(try inMemorySecrets.loadKeyPair())
            let hostKey = StoredKeyPair.generateNew()
            let settings = AppSettings()
            let pairID = "ws-slow-term-stop"
            settings.addPairing(PairedViewer(
                id: pairID,
                deviceName: "Compute Mac",
                partnerPublicKey: viewerKey.publicKeyData.base64EncodedString(),
                partnerPublicKeyId: viewerKey.keyId,
                supportsEgressClient: true,
                pairingOrigin: .standard
            ))
            #expect(settings.setViewerEgressAuthorized(true, for: pairID))
            let hostPairing = PairedHost(
                id: pairID,
                hostName: "Gateway Mac",
                username: "tester",
                partnerPublicKey: hostKey.publicKeyData.base64EncodedString(),
                partnerPublicKeyId: hostKey.keyId
            )
            settings.addHostPairing(hostPairing)

            let pendingDialEntered = AsyncGate()
            let pendingDialRelease = AsyncGate()
            let drainStreamBox = DrainStreamBox()
            let gateway = HostEgressGateway(
                policy: EgressGatewayPolicy(upstreamMode: .direct),
                dnsResolver: { host, _ in
                    if host == "pending.openai.com" {
                        return .success(["142.250.190.61"])
                    }
                    if host == "drain.openai.com" {
                        return .success(["142.250.190.62"])
                    }
                    return .success(["142.250.190.46"])
                },
                dialer: { plan in
                    if case let .directPinnedIP(ip, _) = plan {
                        if ip == "142.250.190.61" {
                            await pendingDialEntered.open()
                            await pendingDialRelease.wait()
                        } else if ip == "142.250.190.62" {
                            let stream = SlowDrainSinkStream(pauseAfterBytes: 1_024)
                            drainStreamBox.set(stream)
                            return stream
                        }
                    }
                    return try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
                }
            )
            defer { Task { await gateway.shutdownAll() } }

            // Configure TerminalStreamService with an active pane owned by `pairID` whose
            // `.streamEnd` stop call intentionally stalls for 300 ms!
            let slowStopSender = SlowStopTerminalStreamSender(streamEndDelay: .milliseconds(300))
            let streams = await Task { @TerminalIOActor in
                let paneContext = StreamContext(paneId: "%99", viewerId: pairID)
                paneContext.finishBootstrap(for: pairID)
                return TerminalStreamService(streamSender: slowStopSender, activeStreams: ["%99": paneContext])
            }.value
            let tmux = TmuxService(tmuxPath: "/must/not/run")
            let connections = HostTerminalConnections()

            let hostViewer = try ConnectedViewer(
                pairedViewer: #require(settings.getPairing(id: pairID)),
                e2eeService: E2EEService(keyPair: hostKey)
            )
            hostViewer.configureTerminalRuntime(streams, executor: TmuxCommandExecutor(tmuxService: tmux), connections: connections)
            hostViewer.configureEgressGateway(gateway) { pubKey, pubKeyID in
                guard let v = settings.getPairing(id: pairID), v.isEgressAuthorized else { return false }
                return v.partnerPublicKey == pubKey && v.partnerPublicKeyId == pubKeyID
            }

            let localProxyManager = LocalEgressProxyManager()
            localProxyManager.configure(settings: settings, viewerConnectionManager: viewerConnectionManager, onActivePortsChanged: { _ in })
            viewerConnectionManager.onEgressTunnelMessage = { hostID, message, epoch in
                localProxyManager.handleInboundTunnelMessage(hostID: hostID, message: message, epoch: epoch)
            }
            viewerConnectionManager.onEgressSessionReset = { hostID, newEpoch in
                localProxyManager.handleRemoteSessionReset(hostID: hostID, newEpoch: newEpoch)
            }
            viewerConnectionManager.onEgressAuthorizationChanged = { hostID, authorized in
                localProxyManager.handleAuthorizationChanged(hostID: hostID, authorized: authorized)
            }

            let probe = LocalEgressProxy(hostID: "probe-slowterm", port: 0, password: "p")
            let localPort = try await probe.start()
            await probe.stop()
            settings.setLocalEgressProxyConfig(LocalEgressProxyConfig(enabled: true, port: localPort), for: pairID)
            await localProxyManager.reconcileAll()
            let localPassword = try #require(try await inMemorySecrets.loadSecret(LocalEgressProxyManager.keychainAccount(for: pairID)))
            defer {
                Task {
                    await pendingDialRelease.open()
                    await localProxyManager.stopAll()
                    await hostViewer.disconnect()
                    await viewerConnectionManager.disconnect(from: pairID)
                }
            }

            let wsURL = try #require(URL(string: "ws://127.0.0.1:\(relay.port)"))
            await hostViewer.connect(
                serverURL: wsURL,
                deviceId: "host-slow",
                deviceName: "Gateway Mac",
                username: "tester",
                publicKey: hostKey.publicKeyData.base64EncodedString(),
                publicKeyId: hostKey.keyId
            )
            await viewerConnectionManager.connect(
                to: hostPairing,
                serverURL: wsURL,
                deviceId: "viewer-slow",
                deviceName: "Compute Mac"
            )
            let viewerClient = try #require(viewerConnectionManager.connection(for: pairID)?.relayClient)
            for _ in 0..<200 {
                let diag = await localProxyManager.proxyDiagnostics(for: pairID)
                if viewerClient.canUseEgressTunnelTransport, viewerClient.hostEgressAuthorized, hostViewer.canUseEgressTunnelTransport, diag?.isAuthorized == true {
                    break
                }
                try? await Task.sleep(for: .milliseconds(15))
            }

            // Establish active + draining + pending dial streams simultaneously before triggering disconnect.
            let activeConn = try await openAuthenticatedHTTPConnectSocket(port: localPort, target: "api.openai.com:443", auth: "ctrlx:\(localPassword)", queue: testQueue)
            defer { activeConn.cancel() }
            let drainConn = try await openAuthenticatedHTTPConnectSocket(port: localPort, target: "drain.openai.com:443", auth: "ctrlx:\(localPassword)", queue: testQueue)
            defer { drainConn.cancel() }
            try await EgressConnectionIO.sendAll(Data(repeating: 0xCC, count: 64 * 1_024), on: drainConn)
            await EgressConnectionIO.sendEOF(on: drainConn)
            let pendingTask = Task {
                try? await rawHTTPConnect(port: localPort, target: "pending.openai.com:443", auth: "ctrlx:\(localPassword)", queue: testQueue)
            }
            try await pendingDialEntered.wait(timeout: .seconds(5))
            for _ in 0..<80 {
                let diag = await gateway.diagnostics(for: pairID)
                if diag?.activeStreams == 1, diag?.pendingDials == 1, (diag?.drainingStreams ?? 0) >= 1 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            let preDiag = await gateway.diagnostics(for: pairID)
            #expect(preDiag?.activeStreams == 1)
            #expect(preDiag?.pendingDials == 1)
            #expect((preDiag?.drainingStreams ?? 0) >= 1)

            // Start timer BEFORE `HostTerminalConnection.suspendTerminal()` begins (at Relay dispatch of `.viewerDisconnected`).
            let drainStream = try #require(drainStreamBox.get())
            let disconnectSentAt = InstantBox()
            relay.setOnViewerDisconnectedSentToHost {
                disconnectSentAt.recordNow()
            }
            await viewerConnectionManager.disconnect(from: pairID)

            for _ in 0..<200 where disconnectSentAt.get() == nil {
                try? await Task.sleep(for: .milliseconds(2))
            }
            let started = try #require(disconnectSentAt.get())
            for _ in 0..<100 {
                let diag = await gateway.diagnostics(for: pairID)
                let closed = await drainStream.wasClosed
                if diag == nil, closed {
                    break
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
            let egressCleanupElapsed = started.duration(to: .now)
            let terminalStopAlreadyDone = slowStopSender.didFinishStop

            #expect(await gateway.diagnostics(for: pairID) == nil)
            #expect(await drainStream.wasClosed == true)
            #expect(egressCleanupElapsed < .milliseconds(200))
            // Egress reset MUST finish BEFORE the 300 ms terminal stream stop finishes!
            #expect(terminalStopAlreadyDone == false)

            // Confirm the 300 ms terminal stop genuinely ran and finishes afterwards.
            for _ in 0..<80 where !slowStopSender.didFinishStop {
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(slowStopSender.didFinishStop == true)
            await pendingDialRelease.open()
            _ = await pendingTask.value
        }
    }

    @Test("Review #3 (Round 4): Multi-stream revocation with paused abort() on stream A and concurrent EOF on stream B closes both sockets in < 200 ms")
    func multiStreamRevocationDuringPausedCloseClosesBothStreamsImmediately() async throws {
        let closeEnteredA = AsyncGate()
        let closePauseA = AsyncGate()
        let streamA = SlowDrainSinkStream(
            pauseAfterBytes: 1_024,
            closeEnteredGate: closeEnteredA,
            closePauseGate: closePauseA
        )
        let streamB = SlowDrainSinkStream(pauseAfterBytes: 1_024)
        let collector = MessageCollector()
        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { host, _ in
                if host == "a.openai.com" {
                    return .success(["142.250.190.71"])
                }
                return .success(["142.250.190.72"])
            },
            dialer: { plan in
                if case let .directPinnedIP(ip, _) = plan, ip == "142.250.190.71" {
                    return streamA
                }
                return streamB
            }
        )
        defer { Task { await gateway.shutdownAll() } }

        let epoch = UUID()
        let inbound = await gateway.attachViewer(viewerID: "v-multi-revoke", epoch: epoch, authorized: true) { msg, _ in
            collector.append(msg)
            return true
        }

        // Open stream A (will enter draining) and stream B (active, paused write).
        #expect(inbound.enqueue(EgressTunnelMessage(.open(streamID: 1, host: "a.openai.com", port: 443, initialWindowBytes: 262_144))))
        #expect(inbound.enqueue(EgressTunnelMessage(.open(streamID: 2, host: "b.openai.com", port: 443, initialWindowBytes: 262_144))))
        #expect(await collector.waitForOpenAck(streamID: 1)?.accepted == true)
        #expect(await collector.waitForOpenAck(streamID: 2)?.accepted == true)

        #expect(inbound.enqueue(EgressTunnelMessage(.data(streamID: 1, payload: Data(repeating: 0x11, count: 8 * 1_024)))))
        #expect(inbound.enqueue(EgressTunnelMessage(.data(streamID: 2, payload: Data(repeating: 0x22, count: 8 * 1_024)))))
        for _ in 0..<80 {
            let pausedA = await streamA.isPaused
            let pausedB = await streamB.isPaused
            if pausedA, pausedB {
                break
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(await streamA.isPaused)
        #expect(await streamB.isPaused)

        // Transition stream A into drainingStreams while stream B remains in activeStreams.
        #expect(inbound.enqueue(EgressTunnelMessage(.close(streamID: 1, reason: .eof))))
        for _ in 0..<80 where await gateway.diagnostics(for: "v-multi-revoke")?.drainingStreams != 1 {
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(await gateway.diagnostics(for: "v-multi-revoke")?.activeStreams == 1)
        #expect(await gateway.diagnostics(for: "v-multi-revoke")?.drainingStreams == 1)

        // Start revocation; it pauses inside stream A's close(). Deliver `.eof` to stream B mid-pause!
        let start = ContinuousClock.now
        let revokeTask = Task {
            await gateway.setViewerAuthorization(viewerID: "v-multi-revoke", authorized: false)
        }
        try await closeEnteredA.wait(timeout: .seconds(5))
        #expect(inbound.enqueue(EgressTunnelMessage(.close(streamID: 2, reason: .eof))))
        try? await Task.sleep(for: .milliseconds(10))
        await closePauseA.open()
        await revokeTask.value

        let elapsed = start.duration(to: .now)
        #expect(elapsed < .milliseconds(200))
        #expect(await streamA.wasClosed == true)
        #expect(await streamB.wasClosed == true)
        #expect(await gateway.diagnostics(for: "v-multi-revoke")?.activeStreams == 0)
        #expect(await gateway.diagnostics(for: "v-multi-revoke")?.drainingStreams == 0)
    }

    @Test("Review #8 (Round 4 ①): LocalEgressProxy.stop() interleaved with local client EOF or reset still notifies Host A and zeroes streams & credits")
    func localProxyStopInterleavedWithClientEOFClosesRemoteHostStream() async throws {
        let password = "stop-eof-race-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.stopeof")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        defer { Task { await gateway.shutdownAll() } }

        let sharedSequence = EgressStreamIDSequence()
        let epoch = UUID()
        let epochAlive = ToggleBox(true)
        let activeProxy = ProxyRouterBox(LocalEgressProxy(hostID: "placeholder", port: 0, password: password))

        let hostInbound = await gateway.attachViewer(viewerID: "v-stopeof", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            await activeProxy.forward(epoch: msgEpoch, message: msg)
            return true
        }

        for trial in 0..<10 {
            let proxy = LocalEgressProxy(
                hostID: "host-stopeof-\(trial)",
                port: 0,
                username: "ctrlx",
                password: password,
                streamIDSequence: sharedSequence
            )
            let port = try await proxy.start()
            activeProxy.set(proxy)
            _ = await proxy.attachRemoteSession(
                epoch: epoch,
                authorized: true,
                isEpochCurrent: { _ in epochAlive.get() }
            ) { msg, _ in
                hostInbound.enqueue(msg)
            }

            let conn = try await openAuthenticatedHTTPConnectSocket(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
            defer { conn.cancel() }
            #expect(await gateway.diagnostics(for: "v-stopeof")?.activeStreams == 1)

            // Concurrently trigger client EOF (even trials) or client reset (odd trials) while `proxy.stop()` runs!
            async let stopTask: Void = proxy.stop()
            async let clientCloseTask: Void = {
                if trial.isMultiple(of: 2) {
                    await EgressConnectionIO.sendEOF(on: conn)
                } else {
                    conn.cancel()
                }
            }()
            _ = await (stopTask, clientCloseTask)

            for _ in 0..<100 {
                let h = await gateway.diagnostics(for: "v-stopeof")
                if h?.activeStreams == 0, h?.pairUnackedPeerBytes == 0, h?.pairInFlightMessages == 0 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
            let h = await gateway.diagnostics(for: "v-stopeof")
            #expect(h?.activeStreams == 0)
            #expect(h?.pairUnackedPeerBytes == 0)
            #expect(h?.pairInFlightMessages == 0)
        }
        epochAlive.set(false)
    }

    @Test("Review #8 (Round 5 ②): HostEgressGateway.resetViewer(reason: .protocolError) survives > 130 rejections, syncs policyUpdate(false) + .close(.protocolError), immediately rejects new requests on same epoch, and recovers on new epoch")
    func hostGatewayProtocolErrorResetDeliversCloseAndReleasesPeerCredits() async throws {
        let password = "proto-err-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.protoerr")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        let pendingEntered = AsyncGate()
        let pendingRelease = AsyncGate()
        let saturated = ToggleBox(false)
        let rejectedProtoControls = CounterBox()
        let collector = MessageCollector()

        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            controlRetryBackoffsMilliseconds: [1, 1, 1, 1],
            sustainedControlRetryIntervalMilliseconds: 2,
            dnsResolver: { host, _ in
                if host == "pending.openai.com" {
                    return .success(["142.250.190.81"])
                }
                return .success(["142.250.190.46"])
            },
            dialer: { plan in
                if case let .directPinnedIP(ip, _) = plan, ip == "142.250.190.81" {
                    await pendingEntered.open()
                    await pendingRelease.wait()
                }
                return try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        let proxy = LocalEgressProxy(hostID: "host-protoerr", port: 0, username: "ctrlx", password: password)
        let port = try await proxy.start()
        defer {
            Task {
                await pendingRelease.open()
                await proxy.stop()
                await gateway.shutdownAll()
            }
        }

        let epoch = UUID()
        let hostInbound = await gateway.attachViewer(viewerID: "v-protoerr", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            if saturated.get() {
                switch msg.operation {
                case .close(_, .protocolError),
                     .policyUpdate(false):
                    rejectedProtoControls.increment()
                default:
                    break
                }
                return false
            }
            collector.append(msg)
            await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await proxy.attachRemoteSession(epoch: epoch, authorized: true) { msg, _ in
            hostInbound.enqueue(msg)
        }
        await gateway.publishPolicyUpdate(viewerID: "v-protoerr")

        // Open stream 1 (active) and stream 2 (pending dial).
        let conn1 = try await openAuthenticatedHTTPConnectSocket(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        defer { conn1.cancel() }
        #expect(try await echoPayload(Data("proto-warm".utf8), over: conn1) == Data("proto-warm".utf8))
        let pendingTask = Task {
            try? await rawHTTPConnect(port: port, target: "pending.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        }
        try await pendingEntered.wait(timeout: .seconds(5))
        #expect(await gateway.diagnostics(for: "v-protoerr")?.activeStreams == 1)
        #expect(await gateway.diagnostics(for: "v-protoerr")?.pendingDials == 1)

        // Trigger `.protocolError` reset under sustained saturation exceeding the old 125-attempt cliff!
        saturated.set(true)
        await gateway.resetViewer(viewerID: "v-protoerr", expectedEpoch: epoch, reason: .protocolError)
        let hostAfterProto = await gateway.diagnostics(for: "v-protoerr")
        #expect(hostAfterProto?.isAuthorized == false)
        #expect(hostAfterProto?.activeStreams == 0)
        #expect(hostAfterProto?.pendingDials == 0)

        for _ in 0..<250 where rejectedProtoControls.value < 130 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(rejectedProtoControls.value >= 130)

        // Recover queue: live session controlFlushTask MUST deliver `.policyUpdate(false)` AND `.close(.protocolError)` for BOTH streams!
        saturated.set(false)
        for _ in 0..<100 {
            let p = await proxy.diagnostics()
            let hasAll = collector.snapshot().contains {
                if case .close(2, .protocolError) = $0.operation {
                    return true
                }
                return false
            }
            if !p.isAuthorized, p.activeStreams == 0, p.pendingOpens == 0, p.pairUnackedPeerBytes == 0, p.pairInFlightMessages == 0, hasAll {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }

        let deliveredProtoCloseIDs = Set(collector.snapshot().compactMap { msg -> UInt32? in
            if case let .close(streamID, .protocolError) = msg.operation {
                return streamID
            }
            return nil
        })
        let sawPolicyFalse = collector.snapshot().contains {
            if case .policyUpdate(false) = $0.operation {
                return true
            }
            return false
        }
        #expect(sawPolicyFalse == true)
        #expect(deliveredProtoCloseIDs.contains(1))
        #expect(deliveredProtoCloseIDs.contains(2))

        let pDiag = await proxy.diagnostics()
        #expect(pDiag.isAuthorized == false)
        #expect(pDiag.activeStreams == 0)
        #expect(pDiag.pendingOpens == 0)
        #expect(pDiag.pairUnackedPeerBytes == 0)
        #expect(pDiag.pairInFlightMessages == 0)

        // Subsequent CONNECT & SOCKS5 on the SAME epoch MUST fail closed immediately (no 15s openAck timeout!).
        let rejectStart = ContinuousClock.now
        let httpAfter = try await rawHTTPConnect(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        let socksAfter = try await rawSOCKS5Connect(port: port, host: "api.openai.com", targetPort: 443, username: "ctrlx", password: password, queue: testQueue)
        #expect(rejectStart.duration(to: .now) < .milliseconds(500))
        #expect(httpAfter.statusLine.contains("503"))
        #expect(socksAfter.replyCode == 0x04)

        // Attaching a fresh Relay epoch restores full egress service cleanly!
        let epoch2 = UUID()
        let hostInbound2 = await gateway.attachViewer(viewerID: "v-protoerr", epoch: epoch2, authorized: true, publishPolicy: false) { msg, msgEpoch in
            await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await proxy.attachRemoteSession(epoch: epoch2, authorized: true) { msg, _ in
            hostInbound2.enqueue(msg)
        }
        await gateway.publishPolicyUpdate(viewerID: "v-protoerr")
        let recoveredPayload = Data("recovered-after-protoerr".utf8)
        #expect(try await httpConnectEcho(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", payload: recoveredPayload, queue: testQueue) == recoveredPayload)

        await pendingRelease.open()
        _ = await pendingTask.value
    }

    @Test("Review #8 (Round 5 ①): LocalEgressProxy.stop() interleaved with HTTP 200 / SOCKS5 0x00 handshake reply still closes Host A stream")
    func localProxyStopInterleavedWithHandshakeReplyClosesRemoteHostStream() async throws {
        let password = "stop-reply-race-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.stopreply")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        defer { Task { await gateway.shutdownAll() } }

        let sharedSequence = EgressStreamIDSequence()
        let epoch = UUID()
        let epochAlive = ToggleBox(true)
        let activeProxy = ProxyRouterBox(LocalEgressProxy(hostID: "placeholder", port: 0, password: password))

        let hostInbound = await gateway.attachViewer(viewerID: "v-stopreply", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            await activeProxy.forward(epoch: msgEpoch, message: msg)
            return true
        }

        for trial in 0..<2 {
            let replyPaused = AsyncGate()
            let replyRelease = AsyncGate()
            let proxy = LocalEgressProxy(
                hostID: "host-stopreply-\(trial)",
                port: 0,
                username: "ctrlx",
                password: password,
                streamIDSequence: sharedSequence
            )
            await proxy.setTestPauseHook { point in
                if case .afterHandshakeReply = point {
                    await replyPaused.open()
                    await replyRelease.wait()
                }
            }
            defer { Task { await replyRelease.open() } }
            let port = try await proxy.start()
            activeProxy.set(proxy)
            _ = await proxy.attachRemoteSession(
                epoch: epoch,
                authorized: true,
                isEpochCurrent: { _ in epochAlive.get() }
            ) { msg, _ in
                hostInbound.enqueue(msg)
            }

            // Send HTTP CONNECT (trial 0) or SOCKS5 CONNECT (trial 1), pause deterministically
            // immediately after the 200/0x00 reply completes and BEFORE the post-`sendAll` guard,
            // then stop the proxy and release so the reentrancy guard runs deterministically (Review #8①).
            let conn = try await connectLocal(port: port, queue: testQueue)
            defer { conn.cancel() }
            if trial.isMultiple(of: 2) {
                let encoded = Data("ctrlx:\(password)".utf8).base64EncodedString()
                let req = "CONNECT api.openai.com:443 HTTP/1.1\r\nHost: api.openai.com:443\r\nProxy-Authorization: Basic \(encoded)\r\n\r\n"
                try await EgressConnectionIO.sendAll(Data(req.utf8), on: conn)
            } else {
                var buf = Data()
                try await socks5AuthPrefix(conn: conn, username: "ctrlx", password: password, buf: &buf)
                let hostBytes = Array("api.openai.com".utf8)
                var req = Data([0x05, 0x01, 0x00, 0x03, UInt8(hostBytes.count)])
                req.append(contentsOf: hostBytes)
                req.append(UInt8((443 >> 8) & 0xFF))
                req.append(UInt8(443 & 0xFF))
                try await EgressConnectionIO.sendAll(req, on: conn)
            }

            try await replyPaused.wait(timeout: .seconds(5))
            #expect(await gateway.diagnostics(for: "v-stopreply")?.activeStreams == 1)
            #expect(await proxy.diagnostics().activeStreams == 1)

            await proxy.stop()
            await replyRelease.open()

            for _ in 0..<100 {
                let h = await gateway.diagnostics(for: "v-stopreply")
                if h?.activeStreams == 0, h?.pairUnackedPeerBytes == 0, h?.pairInFlightMessages == 0 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
            let h = await gateway.diagnostics(for: "v-stopreply")
            #expect(h?.activeStreams == 0)
            #expect(h?.pairUnackedPeerBytes == 0)
            #expect(h?.pairInFlightMessages == 0)
        }
        epochAlive.set(false)
    }

    @Test("Review #8 (Round 5 ③): Host B inbound queue overflow notifies Host A (.close(.protocolError)), fails closed with 503 on same epoch, and recovers on new epoch")
    func localProxyProtocolErrorOverflowNotifiesHostAndFailsClosedUntilReconnect() async throws {
        let password = "proxy-overflow-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.proxyoverflow")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        let pendingEntered = AsyncGate()
        let pendingRelease = AsyncGate()
        let proxySaturated = ToggleBox(false)
        let rejectedProxyProtoCloses = CounterBox()
        let hostCollector = MessageCollector()

        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { host, _ in
                if host == "pending.openai.com" {
                    return .success(["142.250.190.91"])
                }
                return .success(["142.250.190.46"])
            },
            dialer: { plan in
                if case let .directPinnedIP(ip, _) = plan, ip == "142.250.190.91" {
                    await pendingEntered.open()
                    await pendingRelease.wait()
                }
                return try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        let proxy = LocalEgressProxy(
            hostID: "host-proxyoverflow",
            port: 0,
            username: "ctrlx",
            password: password,
            controlRetryBackoffsMilliseconds: [2, 2, 2, 2],
            sustainedControlRetryIntervalMilliseconds: 5
        )
        let port = try await proxy.start()
        defer {
            Task {
                await pendingRelease.open()
                await proxy.stop()
                await gateway.shutdownAll()
            }
        }

        let epoch1 = UUID()
        let hostInbound = await gateway.attachViewer(viewerID: "v-proxyoverflow", epoch: epoch1, authorized: true, publishPolicy: false) { msg, msgEpoch in
            await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await proxy.attachRemoteSession(epoch: epoch1, authorized: true) { msg, _ in
            if proxySaturated.get() {
                if case .close(_, .protocolError) = msg.operation {
                    rejectedProxyProtoCloses.increment()
                }
                return false
            }
            hostCollector.append(msg)
            return hostInbound.enqueue(msg)
        }
        await gateway.publishPolicyUpdate(viewerID: "v-proxyoverflow")

        // Open stream 1 (active) and stream 2 (pending dial on Host A).
        let conn1 = try await openAuthenticatedHTTPConnectSocket(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        defer { conn1.cancel() }
        #expect(try await echoPayload(Data("overflow-warm".utf8), over: conn1) == Data("overflow-warm".utf8))
        let pendingTask = Task {
            try? await rawHTTPConnect(port: port, target: "pending.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        }
        try await pendingEntered.wait(timeout: .seconds(5))
        #expect(await gateway.diagnostics(for: "v-proxyoverflow")?.activeStreams == 1)
        #expect(await gateway.diagnostics(for: "v-proxyoverflow")?.pendingDials == 1)

        // Trigger Host B same-epoch protocolError (as on inbound channel overflow) under initial saturation!
        proxySaturated.set(true)
        await proxy.resetForProtocolError(expectedEpoch: epoch1)

        for _ in 0..<150 where rejectedProxyProtoCloses.value < 10 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(rejectedProxyProtoCloses.value >= 10)

        // Re-attaching on the SAME failed epoch must keep fail-closed and MUST NOT wipe pendingCloses!
        _ = await proxy.attachRemoteSession(epoch: epoch1, authorized: true) { msg, _ in
            if proxySaturated.get() {
                if case .close(_, .protocolError) = msg.operation {
                    rejectedProxyProtoCloses.increment()
                }
                return false
            }
            hostCollector.append(msg)
            return hostInbound.enqueue(msg)
        }
        #expect(await proxy.diagnostics().isAuthorized == false)
        let failClosedReply = try await rawHTTPConnect(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        #expect(failClosedReply.statusLine.contains("503"))

        // Recover queue: Host A receives `.close(.protocolError)` for BOTH stream 1 and stream 2 and zeroes streams & credits!
        proxySaturated.set(false)
        for _ in 0..<100 {
            let h = await gateway.diagnostics(for: "v-proxyoverflow")
            if h?.activeStreams == 0, h?.pendingDials == 0, h?.pairUnackedPeerBytes == 0, h?.pairInFlightMessages == 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let hDiag = await gateway.diagnostics(for: "v-proxyoverflow")
        #expect(hDiag?.activeStreams == 0)
        #expect(hDiag?.pendingDials == 0)
        #expect(hDiag?.pairUnackedPeerBytes == 0)
        #expect(hDiag?.pairInFlightMessages == 0)

        let deliveredIDs = Set(hostCollector.snapshot().compactMap { msg -> UInt32? in
            if case let .close(id, .protocolError) = msg.operation {
                return id
            }
            return nil
        })
        #expect(deliveredIDs.contains(1))
        #expect(deliveredIDs.contains(2))

        // Fresh epoch recovers service cleanly!
        let epoch2 = UUID()
        let hostInbound2 = await gateway.attachViewer(viewerID: "v-proxyoverflow", epoch: epoch2, authorized: true, publishPolicy: false) { msg, msgEpoch in
            await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await proxy.attachRemoteSession(epoch: epoch2, authorized: true) { msg, _ in
            hostInbound2.enqueue(msg)
        }
        await gateway.publishPolicyUpdate(viewerID: "v-proxyoverflow")
        let recovered = Data("proxy-overflow-recovered".utf8)
        #expect(try await httpConnectEcho(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", payload: recovered, queue: testQueue) == recovered)

        await pendingRelease.open()
        _ = await pendingTask.value
    }

    @Test("Review #8 (Round 6 ③): Host B protocolError interleaved after accepted openAck or concurrent open send still closes Host A stream")
    func localProxyProtocolErrorInterleavedWithAcceptedOpenAckClosesHostStream() async throws {
        let password = "proto-ack-interleave-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.protoack")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        let proxy = LocalEgressProxy(
            hostID: "host-protoack",
            port: 0,
            username: "ctrlx",
            password: password,
            controlRetryBackoffsMilliseconds: [2, 2, 2],
            sustainedControlRetryIntervalMilliseconds: 5
        )
        let port = try await proxy.start()
        let activationPaused = AsyncGate()
        let activationRelease = AsyncGate()
        let openSendPaused = AsyncGate()
        let openSendRelease = AsyncGate()
        defer {
            Task {
                await activationRelease.open()
                await openSendRelease.open()
                await proxy.stop()
                await gateway.shutdownAll()
            }
        }

        // Phase 1: `completePendingOpen(.accepted)` has removed `pendingOpens[1]`, and `handleLocalClient`
        // pauses before activating/registering `activeStreams[1]`. Trigger `resetForProtocolError` here
        // and verify Host A receives `.close(1, .protocolError)` and zeroes streams & credits.
        let epoch1 = UUID()
        let phase1Collector = MessageCollector()
        let hostInbound1 = await gateway.attachViewer(viewerID: "v-protoack", epoch: epoch1, authorized: true, publishPolicy: false) { msg, msgEpoch in
            await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await proxy.attachRemoteSession(epoch: epoch1, authorized: true) { msg, _ in
            phase1Collector.append(msg)
            return hostInbound1.enqueue(msg)
        }
        await proxy.setTestPauseHook { point in
            if case .beforeActivateStream = point {
                await activationPaused.open()
                await activationRelease.wait()
            }
        }

        let clientTask1 = Task {
            try await rawHTTPConnect(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        }

        try await activationPaused.wait(timeout: .seconds(5))
        #expect(await gateway.diagnostics(for: "v-protoack")?.activeStreams == 1)
        let midProxyDiag = await proxy.diagnostics()
        #expect(midProxyDiag.pendingOpens == 0)
        #expect(midProxyDiag.activeStreams == 0)

        await proxy.resetForProtocolError(expectedEpoch: epoch1)
        await activationRelease.open()

        let reply1 = try await clientTask1.value
        #expect(reply1.statusLine.contains("503"))

        for _ in 0..<100 {
            let h = await gateway.diagnostics(for: "v-protoack")
            if h?.activeStreams == 0, h?.pairUnackedPeerBytes == 0, h?.pairInFlightMessages == 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let hDiag1 = await gateway.diagnostics(for: "v-protoack")
        #expect(hDiag1?.activeStreams == 0)
        #expect(hDiag1?.pairUnackedPeerBytes == 0)
        #expect(hDiag1?.pairInFlightMessages == 0)
        let deliveredProtoClose1 = phase1Collector.snapshot().contains { msg in
            if case .close(1, .protocolError) = msg.operation {
                return true
            }
            return false
        }
        #expect(deliveredProtoClose1)

        // Phase 2 (sibling path): `requestRemoteOpen`'s in-flight `send(.open)` completes AFTER
        // `resetForProtocolError` already tore down `pendingOpens` and sent an earlier `.close`.
        // Verify a trailing `.close(.protocolError)` is sent after `.open` so Host A leaks nothing.
        await proxy.setTestPauseHook(nil)
        let epoch2 = UUID()
        let phase2Collector = MessageCollector()
        let hostInbound2 = await gateway.attachViewer(viewerID: "v-protoack", epoch: epoch2, authorized: true, publishPolicy: false) { msg, msgEpoch in
            await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await proxy.attachRemoteSession(epoch: epoch2, authorized: true) { msg, _ in
            if case .open = msg.operation {
                await openSendPaused.open()
                await openSendRelease.wait()
            }
            phase2Collector.append(msg)
            return hostInbound2.enqueue(msg)
        }

        let clientTask2 = Task {
            try await rawHTTPConnect(port: port, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        }

        try await openSendPaused.wait(timeout: .seconds(5))
        #expect(await proxy.diagnostics().pendingOpens == 1)

        await proxy.resetForProtocolError(expectedEpoch: epoch2)
        for _ in 0..<100 {
            let hasEarlyClose = phase2Collector.snapshot().contains { msg in
                if case .close(_, .protocolError) = msg.operation {
                    return true
                }
                return false
            }
            if hasEarlyClose {
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        await openSendRelease.open()

        let reply2 = try await clientTask2.value
        #expect(reply2.statusLine.contains("503"))

        let isOpen: (EgressTunnelMessage) -> Bool = { msg in
            if case .open = msg.operation {
                return true
            }
            return false
        }
        let isProtocolClose: (EgressTunnelMessage) -> Bool = { msg in
            if case .close(_, .protocolError) = msg.operation {
                return true
            }
            return false
        }

        for _ in 0..<100 {
            let events = phase2Collector.snapshot()
            let openIndex = events.lastIndex(where: isOpen)
            let closeIndex = events.lastIndex(where: isProtocolClose)
            let h = await gateway.diagnostics(for: "v-protoack")
            if
                let openIndex,
                let closeIndex,
                closeIndex > openIndex,
                h?.activeStreams == 0,
                h?.pendingDials == 0,
                h?.pairUnackedPeerBytes == 0,
                h?.pairInFlightMessages == 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let events2 = phase2Collector.snapshot()
        let openIndex2 = try #require(events2.lastIndex(where: isOpen))
        let closeIndex2 = try #require(events2.lastIndex(where: isProtocolClose))
        #expect(closeIndex2 > openIndex2)

        let hDiag2 = await gateway.diagnostics(for: "v-protoack")
        #expect(hDiag2?.activeStreams == 0)
        #expect(hDiag2?.pendingDials == 0)
        #expect(hDiag2?.pairUnackedPeerBytes == 0)
        #expect(hDiag2?.pairInFlightMessages == 0)
    }

    @Test("Review #8 (Round 5 ② production WebSocket): Host A protocolError over real Relay v2 immediately rejects subsequent CONNECT with 503 and recovers on reconnect")
    @MainActor
    func hostProtocolErrorOverProductionWebSocketRejectsImmediatelyAndRecoversOnReconnect() async throws {
        VersionOverrideLease.acquire("3.1.61")
        defer { VersionOverrideLease.release() }

        let inMemorySecrets = SecretsService.inMemory()
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = inMemorySecrets
            $0[RelayCredentials.self] = .inMemory()
        } operation: {
            let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.wsprotoerr")
            let echoServer = try await LoopbackEchoServer.start()
            defer { Task { await echoServer.stop() } }
            let relay = try await LoopbackRelayBridge.start(advertiseTransportV2: true)
            defer { relay.stop() }

            let viewerConnectionManager = try await ViewerConnectionManager()
            let viewerKey = try #require(try inMemorySecrets.loadKeyPair())
            let hostKey = StoredKeyPair.generateNew()
            let settings = AppSettings()
            let pairID = "ws-protoerr-pair"
            settings.addPairing(PairedViewer(
                id: pairID,
                deviceName: "Compute Mac",
                partnerPublicKey: viewerKey.publicKeyData.base64EncodedString(),
                partnerPublicKeyId: viewerKey.keyId,
                supportsEgressClient: true,
                pairingOrigin: .standard
            ))
            #expect(settings.setViewerEgressAuthorized(true, for: pairID))
            let hostPairing = PairedHost(
                id: pairID,
                hostName: "Gateway Mac",
                username: "tester",
                partnerPublicKey: hostKey.publicKeyData.base64EncodedString(),
                partnerPublicKeyId: hostKey.keyId
            )
            settings.addHostPairing(hostPairing)

            let gateway = HostEgressGateway(
                policy: EgressGatewayPolicy(upstreamMode: .direct),
                dnsResolver: { _, _ in .success(["142.250.190.46"]) },
                dialer: { _ in
                    try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
                }
            )
            defer { Task { await gateway.shutdownAll() } }

            let tmux = TmuxService(tmuxPath: "/must/not/run")
            let controls = TmuxControlClientManager(tmuxPath: "/must/not/run")
            let panes = PaneStreamManager(tmuxService: tmux, controlClientManager: controls)
            let connections = HostTerminalConnections()
            let streams = TerminalStreamService(streamSender: connections, paneStreamManager: panes)

            let hostViewer = try ConnectedViewer(
                pairedViewer: #require(settings.getPairing(id: pairID)),
                e2eeService: E2EEService(keyPair: hostKey)
            )
            hostViewer.configureTerminalRuntime(streams, executor: TmuxCommandExecutor(tmuxService: tmux), connections: connections)
            hostViewer.configureEgressGateway(gateway) { pubKey, pubKeyID in
                guard let v = settings.getPairing(id: pairID), v.isEgressAuthorized else { return false }
                return v.partnerPublicKey == pubKey && v.partnerPublicKeyId == pubKeyID
            }

            let localProxyManager = LocalEgressProxyManager()
            localProxyManager.configure(settings: settings, viewerConnectionManager: viewerConnectionManager, onActivePortsChanged: { _ in })
            viewerConnectionManager.onEgressTunnelMessage = { hostID, message, epoch in
                localProxyManager.handleInboundTunnelMessage(hostID: hostID, message: message, epoch: epoch)
            }
            viewerConnectionManager.onEgressSessionReset = { hostID, newEpoch in
                localProxyManager.handleRemoteSessionReset(hostID: hostID, newEpoch: newEpoch)
            }
            viewerConnectionManager.onEgressAuthorizationChanged = { hostID, authorized in
                localProxyManager.handleAuthorizationChanged(hostID: hostID, authorized: authorized)
            }

            let probe = LocalEgressProxy(hostID: "probe-wsproto", port: 0, password: "p")
            let localPort = try await probe.start()
            await probe.stop()
            settings.setLocalEgressProxyConfig(LocalEgressProxyConfig(enabled: true, port: localPort), for: pairID)
            await localProxyManager.reconcileAll()
            let localPassword = try #require(try await inMemorySecrets.loadSecret(LocalEgressProxyManager.keychainAccount(for: pairID)))
            defer {
                Task {
                    await localProxyManager.stopAll()
                    await hostViewer.disconnect()
                    await viewerConnectionManager.disconnect(from: pairID)
                }
            }

            let wsURL = try #require(URL(string: "ws://127.0.0.1:\(relay.port)"))
            await hostViewer.connect(
                serverURL: wsURL,
                deviceId: "host-proto",
                deviceName: "Gateway Mac",
                username: "tester",
                publicKey: hostKey.publicKeyData.base64EncodedString(),
                publicKeyId: hostKey.keyId
            )
            await viewerConnectionManager.connect(
                to: hostPairing,
                serverURL: wsURL,
                deviceId: "viewer-proto",
                deviceName: "Compute Mac"
            )
            let viewerClient = try #require(viewerConnectionManager.connection(for: pairID)?.relayClient)
            for _ in 0..<200 {
                let diag = await localProxyManager.proxyDiagnostics(for: pairID)
                if viewerClient.canUseEgressTunnelTransport, viewerClient.hostEgressAuthorized, hostViewer.canUseEgressTunnelTransport, diag?.isAuthorized == true {
                    break
                }
                try? await Task.sleep(for: .milliseconds(15))
            }

            let liveConn = try await openAuthenticatedHTTPConnectSocket(port: localPort, target: "api.openai.com:443", auth: "ctrlx:\(localPassword)", queue: testQueue)
            defer { liveConn.cancel() }
            #expect(await gateway.diagnostics(for: pairID)?.activeStreams == 1)

            // Trigger `.protocolError` on Host A over the live production WebSocket stack.
            let epoch1 = viewerClient.currentHostConnectionEpoch
            await gateway.resetViewer(viewerID: pairID, reason: .protocolError)

            for _ in 0..<150 {
                let diag = await localProxyManager.proxyDiagnostics(for: pairID)
                if diag?.isAuthorized == false, diag?.activeStreams == 0, !viewerClient.hostEgressAuthorized {
                    break
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(viewerClient.hostEgressAuthorized == false)
            #expect(await localProxyManager.proxyDiagnostics(for: pairID)?.activeStreams == 0)

            // Subsequent CONNECT on the SAME live Relay connection MUST fail immediately with 503 (never 15s timeout!).
            let start = ContinuousClock.now
            let rejected = try await rawHTTPConnect(port: localPort, target: "api.openai.com:443", auth: "ctrlx:\(localPassword)", queue: testQueue)
            #expect(start.duration(to: .now) < .milliseconds(500))
            #expect(rejected.statusLine.contains("503"))

            // Reconnect on a brand-new Relay epoch restores egress service cleanly!
            await viewerConnectionManager.reconnect(
                to: hostPairing,
                serverURL: wsURL,
                deviceId: "viewer-proto",
                deviceName: "Compute Mac"
            )
            for _ in 0..<200 {
                let diag = await localProxyManager.proxyDiagnostics(for: pairID)
                if
                    viewerClient.currentHostConnectionEpoch != epoch1,
                    viewerClient.canUseEgressTunnelTransport,
                    viewerClient.hostEgressAuthorized,
                    hostViewer.canUseEgressTunnelTransport,
                    diag?.isAuthorized == true {
                    break
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            #expect(viewerClient.currentHostConnectionEpoch != epoch1)
            let recoveredPayload = Data("ws-protoerr-recovered".utf8)
            #expect(try await httpConnectEcho(port: localPort, target: "api.openai.com:443", auth: "ctrlx:\(localPassword)", payload: recoveredPayload, queue: testQueue) == recoveredPayload)
        }
    }

    @Test("Default LocalEgressProxy + HostEgressGateway sustain > 16 (24) simultaneous live tunnels without streamLimitExceeded")
    func defaultProxyAndGatewaySupportMoreThan16ConcurrentTunnels() async throws {
        let password = "high-concurrency-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.highconcurrency")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        let proxy = LocalEgressProxy(
            hostID: "host-highconc",
            port: 0,
            username: "ctrlx",
            password: password
        )
        let port = try await proxy.start()
        defer {
            Task {
                await proxy.stop()
                await gateway.shutdownAll()
            }
        }

        let epoch = UUID()
        let hostInbound = await gateway.attachViewer(viewerID: "v-highconc", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await proxy.attachRemoteSession(epoch: epoch, authorized: true) { msg, _ in
            hostInbound.enqueue(msg)
        }
        await gateway.publishPolicyUpdate(viewerID: "v-highconc")

        // Open 24 simultaneous live TCP tunnels (well past the legacy 16-stream ceiling) and keep all open concurrently.
        let tunnelCount = 24
        var connections: [NWConnection] = []
        connections.reserveCapacity(tunnelCount)
        defer {
            for conn in connections {
                conn.cancel()
            }
        }
        for i in 0..<tunnelCount {
            let conn = try await openAuthenticatedHTTPConnectSocket(
                port: port,
                target: "api.openai.com:443",
                auth: "ctrlx:\(password)",
                queue: testQueue
            )
            connections.append(conn)
            let payload = Data("concurrent-tunnel-\(i)".utf8)
            #expect(try await echoPayload(payload, over: conn) == payload)
        }

        #expect(await proxy.diagnostics().activeStreams == tunnelCount)
        #expect(await gateway.diagnostics(for: "v-highconc")?.activeStreams == tunnelCount)

        // Close all 24 tunnels cleanly and verify both ends release all slots and credits.
        for conn in connections {
            conn.cancel()
        }
        connections.removeAll()

        for _ in 0..<150 {
            let pDiag = await proxy.diagnostics()
            let hDiag = await gateway.diagnostics(for: "v-highconc")
            if
                pDiag.activeStreams == 0,
                hDiag?.activeStreams == 0,
                pDiag.pairUnackedPeerBytes == 0,
                hDiag?.pairUnackedPeerBytes == 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await proxy.diagnostics().activeStreams == 0)
        #expect(await gateway.diagnostics(for: "v-highconc")?.activeStreams == 0)
        #expect(await proxy.diagnostics().pairUnackedPeerBytes == 0)
        #expect(await gateway.diagnostics(for: "v-highconc")?.pairUnackedPeerBytes == 0)
    }

    @Test("Review #1 (256-stream): Burst of 240 concurrent opens over real RelayPeerTransport with delayed ACKs never saturates 224-job queue or resets active stream")
    func burstOpenControlsThroughDelayedRelayTransportNeverResetActiveStream() async throws {
        try await withDependencies {
            $0[SecretsService.self] = .inMemory()
        } operation: {
            let password = "burst-open-transport-secret"
            let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.burstopen")
            let echoServer = try await LoopbackEchoServer.start()
            defer { Task { await echoServer.stop() } }

            final class IdleOutboundStream: EgressOutboundStream, @unchecked Sendable {
                private let gate = AsyncGate()
                func read(maxBytes _: Int) async throws -> EgressReadResult {
                    await gate.wait()
                    throw EgressConnectionError.cancelled
                }

                func write(_: Data) async throws { }
                func close() async {
                    await gate.open()
                }
            }

            final class PeakDepthBox: @unchecked Sendable {
                private let lock = NSLock()
                var peak = 0
                func record(_ value: Int) {
                    lock.withLock { peak = max(peak, value) }
                }

                func value() -> Int {
                    lock.withLock { peak }
                }
            }

            let viewerKey = StoredKeyPair.generateNew()
            let hostKey = StoredKeyPair.generateNew()
            let viewerE2EE = E2EEService(keyPair: viewerKey)
            let hostE2EE = E2EEService(keyPair: hostKey)
            try await viewerE2EE.establishSession(partnerPublicKey: hostKey.publicKeyData, partnerKeyId: hostKey.keyId, pairId: "burst-pair")
            try await hostE2EE.establishSession(partnerPublicKey: viewerKey.publicKeyData, partnerKeyId: viewerKey.keyId, pairId: "burst-pair")

            let viewerTransport = RelayPeerTransport()
            let hostTransport = RelayPeerTransport()
            let config = RelayTransportConfig(chunkBytes: 16_384, maximumInFlightChunks: 32)
            await viewerTransport.configure(config, binaryAttachments: true)
            await hostTransport.configure(config, binaryAttachments: true)

            let gateway = HostEgressGateway(
                policy: EgressGatewayPolicy(upstreamMode: .direct),
                dnsResolver: { host, _ in
                    if host == "burst.openai.com" {
                        return .success(["142.250.190.48"])
                    }
                    return .success(["142.250.190.46"])
                },
                dialer: { plan in
                    if case let .directPinnedIP(ip, _) = plan, ip == "142.250.190.48" {
                        return IdleOutboundStream()
                    }
                    return try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
                }
            )
            let proxy = LocalEgressProxy(
                hostID: "host-burstopen",
                port: 0,
                username: "ctrlx",
                password: password
            )
            let port = try await proxy.start()
            defer {
                Task {
                    await proxy.stop()
                    await gateway.shutdownAll()
                    await viewerTransport.reset()
                    await hostTransport.reset()
                }
            }

            let epoch = UUID()
            let epochAlive = ToggleBox(true)
            let ackDelayEnabled = ToggleBox(false)
            let peakViewerDepth = PeakDepthBox()
            let peakHostDepth = PeakDepthBox()
            let openSentCount = CounterBox()
            let openAckSentCount = CounterBox()
            let openRejectedByTransport = CounterBox()
            let openAckRejectedByTransport = CounterBox()

            // Real RelayPeerTransport (224 normal queue cap) in BOTH directions with delayed forwarding ACKs!
            let hostInbound = await gateway.attachViewer(viewerID: "v-burstopen", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
                if case .openAck = msg.operation {
                    openAckSentCount.increment()
                }
                let sendTask = await hostTransport.enqueue(
                    .egressTunnel(msg),
                    isValid: { true },
                    waitForForwarding: true,
                    encode: { try await hostE2EE.encrypt($0) },
                    send: { frameBytes in
                        do {
                            let frame = try RelayTransportFrame(decoding: frameBytes, maxChunkBytes: RelayTransportConfig.maximumChunkBytes)
                            if let assembled = try await viewerTransport.receive(frameBytes) {
                                let decrypted = try await viewerTransport.decrypt(assembled, using: viewerE2EE)
                                if case let .egressTunnel(delivered) = decrypted {
                                    await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: delivered)
                                }
                            }
                            let ack = try frame.acknowledgement.encode()
                            Task {
                                if ackDelayEnabled.get() {
                                    try? await Task.sleep(for: .milliseconds(25))
                                }
                                _ = try? await hostTransport.receive(ack)
                            }
                            return true
                        } catch {
                            return false
                        }
                    }
                )
                peakHostDepth.record(await hostTransport.queueInfo.depth)
                let ok = await sendTask.value
                if !ok, case .openAck = msg.operation {
                    openAckRejectedByTransport.increment()
                }
                return ok
            }

            _ = await proxy.attachRemoteSession(
                epoch: epoch,
                authorized: true,
                isEpochCurrent: { _ in epochAlive.get() }
            ) { msg, _ in
                if case .open = msg.operation {
                    openSentCount.increment()
                }
                let sendTask = await viewerTransport.enqueue(
                    .egressTunnel(msg),
                    isValid: { true },
                    waitForForwarding: true,
                    encode: { try await viewerE2EE.encrypt($0) },
                    send: { frameBytes in
                        do {
                            let frame = try RelayTransportFrame(decoding: frameBytes, maxChunkBytes: RelayTransportConfig.maximumChunkBytes)
                            if let assembled = try await hostTransport.receive(frameBytes) {
                                let decrypted = try await hostTransport.decrypt(assembled, using: hostE2EE)
                                if case let .egressTunnel(delivered) = decrypted {
                                    _ = hostInbound.enqueue(delivered)
                                }
                            }
                            let ack = try frame.acknowledgement.encode()
                            Task {
                                if ackDelayEnabled.get() {
                                    try? await Task.sleep(for: .milliseconds(25))
                                }
                                _ = try? await viewerTransport.receive(ack)
                            }
                            return true
                        } catch {
                            return false
                        }
                    }
                )
                peakViewerDepth.record(await viewerTransport.queueInfo.depth)
                let ok = await sendTask.value
                if !ok, case .open = msg.operation {
                    openRejectedByTransport.increment()
                }
                return ok
            }
            await gateway.publishPolicyUpdate(viewerID: "v-burstopen")

            // 1. Establish a healthy active tunnel BEFORE the burst.
            let activeConn = try await openAuthenticatedHTTPConnectSocket(
                port: port,
                target: "api.openai.com:443",
                auth: "ctrlx:\(password)",
                queue: testQueue
            )
            defer { activeConn.cancel() }
            #expect(try await echoPayload(Data("pre-burst-ok".utf8), over: activeConn) == Data("pre-burst-ok".utf8))

            // 2. Pre-connect 240 loopback sockets (paced below macOS `kern.ipc.somaxconn = 128` so
            // kernel SYN backlog never drops handshakes), then release all 240 HTTP CONNECT requests
            // at the exact same instant so > 224 `.open` / `.openAck` operations collide simultaneously
            // on the real `RelayPeerTransport` (224-job normal queue cap) under 25 ms delayed ACKs.
            let burstCount = 240
            let connectGate = EgressConcurrencyGate(limit: 32)
            let preconnected: [(Int, NWConnection)] = try await withThrowingTaskGroup(of: (Int, NWConnection).self) { group in
                for i in 0..<burstCount {
                    group.addTask {
                        let connResult: Result<NWConnection, Error>? = await connectGate.withPermit {
                            do {
                                let conn = try await connectLocal(port: port, queue: testQueue)
                                return .success(conn)
                            } catch {
                                return .failure(error)
                            }
                        }
                        guard let connResult else {
                            throw EgressConnectionError.cancelled
                        }
                        let conn = try connResult.get()
                        return (i, conn)
                    }
                }
                var list: [(Int, NWConnection)] = []
                list.reserveCapacity(burstCount)
                for try await pair in group {
                    list.append(pair)
                }
                return list
            }
            defer {
                for (_, conn) in preconnected {
                    conn.cancel()
                }
            }

            ackDelayEnabled.set(true)
            let encodedAuth = Data("ctrlx:\(password)".utf8).base64EncodedString()
            let connectRequest = Data(
                "CONNECT burst.openai.com:443 HTTP/1.1\r\nHost: burst.openai.com:443\r\nProxy-Authorization: Basic \(encodedAuth)\r\n\r\n".utf8
            )
            let burstTask = Task { () -> [String] in
                await withTaskGroup(of: String?.self) { group in
                    for (i, conn) in preconnected {
                        group.addTask {
                            do {
                                try await EgressConnectionIO.sendAll(connectRequest, on: conn)
                            } catch {
                                conn.cancel()
                                return "send(\(i)): \(error)"
                            }
                            do {
                                var buf = Data()
                                let header = try await EgressConnectionIO.readHTTPHeaderBlock(from: conn, buffer: &buf, maxBytes: 8_192)
                                let firstLine = String(decoding: header, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
                                guard firstLine.contains("200") else {
                                    conn.cancel()
                                    return "status(\(i)): \(firstLine)"
                                }
                                return nil
                            } catch {
                                conn.cancel()
                                return "read(\(i)): \(error)"
                            }
                        }
                    }
                    var errors: [String] = []
                    for await err in group {
                        if let err {
                            errors.append(err)
                        }
                    }
                    return errors
                }
            }

            // Continuously verify the existing active SSE/WebSocket tunnel stays healthy throughout the entire open storm!
            for round in 0..<10 {
                let chunk = Data("active-sse-chunk-\(round)".utf8)
                let echoed = try await echoPayload(chunk, over: activeConn)
                #expect(echoed == chunk)
            }

            let burstErrors = await burstTask.value
            #expect(
                burstErrors.isEmpty,
                "Burst open failures (\(burstErrors.count)/\(burstCount)) openSent=\(openSentCount.value) openAckSent=\(openAckSentCount.value) openRej=\(openRejectedByTransport.value) ackRej=\(openAckRejectedByTransport.value) peakV=\(peakViewerDepth.value()) peakH=\(peakHostDepth.value()): \(burstErrors.prefix(8).joined(separator: " | "))"
            )
            #expect(openSentCount.value == burstCount + 1)
            #expect(openAckSentCount.value == burstCount + 1)
            #expect(openRejectedByTransport.value == 0)
            #expect(openAckRejectedByTransport.value == 0)
            #expect(peakViewerDepth.value() < 224)
            #expect(peakHostDepth.value() < 224)
            #expect(await gateway.diagnostics(for: "v-burstopen")?.activeStreams == burstCount + 1)
            #expect(await proxy.diagnostics().activeStreams == burstCount + 1)
            #expect(try await echoPayload(Data("post-burst-still-alive".utf8), over: activeConn) == Data("post-burst-still-alive".utf8))

            // Tear down cleanly before exiting so the 241 loopback sockets and detached close
            // tasks do not spill into subsequent serialized tests.
            epochAlive.set(false)
            for (_, conn) in preconnected {
                conn.cancel()
            }
            activeConn.cancel()
            await proxy.stop()
            await gateway.shutdownAll()
            await viewerTransport.reset()
            await hostTransport.reset()
            await echoServer.stop()
        }
    }

    @Test("Review #2 (256-stream): Terminal failure observer cleans up credit-exhausted streams parked in waitForReadWindow and frees 1 MiB pair budget")
    func backpressuredStreamFailureReleasesCreditsAndPairBudget() async throws {
        let password = "backpressure-fail-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.bpfail")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        final class FailingOutboundStream: EgressOutboundStream, @unchecked Sendable {
            private let lock = NSLock()
            private var remainingToEmit: Int
            private var onFailure: (@Sendable () -> Void)?
            private var closed = false
            private let blockGate = AsyncGate()

            init(emitBytes: Int) {
                self.remainingToEmit = emitBytes
            }

            func read(maxBytes: Int) async throws -> EgressReadResult {
                let take: Int = lock.withLock {
                    guard !closed else { return -1 }
                    let n = min(maxBytes, remainingToEmit)
                    remainingToEmit -= n
                    return n
                }
                if take < 0 {
                    throw EgressConnectionError.cancelled
                }
                if take > 0 {
                    return EgressReadResult(data: Data(repeating: 0x5A, count: take), isEOF: false)
                }
                await blockGate.wait()
                throw EgressConnectionError.cancelled
            }

            func write(_: Data) async throws { }

            func setOnFailure(_ handler: (@Sendable () -> Void)?) {
                lock.withLock { onFailure = handler }
            }

            func triggerFailure() {
                let cb: (@Sendable () -> Void)? = lock.withLock {
                    let existing = onFailure
                    onFailure = nil
                    return existing
                }
                cb?()
            }

            func close() async {
                lock.withLock {
                    closed = true
                    onFailure = nil
                }
                await blockGate.open()
            }
        }

        final class StreamCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var streams: [FailingOutboundStream] = []
            func append(_ stream: FailingOutboundStream) {
                lock.withLock { streams.append(stream) }
            }

            func all() -> [FailingOutboundStream] {
                lock.withLock { streams }
            }
        }

        let failingStreams = StreamCollector()
        let blockWindowUpdates = ToggleBox(true)

        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { host, _ in
                if host == "healthy.openai.com" {
                    return .success(["142.250.190.47"])
                }
                return .success(["142.250.190.46"])
            },
            dialer: { plan in
                if case let .directPinnedIP(ip, _) = plan, ip == "142.250.190.47" {
                    return try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
                }
                // Emit 320 KiB (> 256 KiB per-stream window) so readTask exhausts its 256 KiB window
                // and parks in `waitForReadWindow` with NO active `read()` or `write()` call!
                let stream = FailingOutboundStream(emitBytes: 320 * 1_024)
                failingStreams.append(stream)
                return stream
            }
        )
        let proxy = LocalEgressProxy(
            hostID: "host-bpfail",
            port: 0,
            username: "ctrlx",
            password: password
        )
        let port = try await proxy.start()
        defer {
            Task {
                await proxy.stop()
                await gateway.shutdownAll()
            }
        }

        let epoch = UUID()
        let hostInbound = await gateway.attachViewer(viewerID: "v-bpfail", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await proxy.attachRemoteSession(epoch: epoch, authorized: true) { msg, _ in
            // Drop viewer-to-host `windowUpdate` so Host A exhausts the entire 1 MiB pair budget across 4 streams!
            if blockWindowUpdates.get(), case .windowUpdate = msg.operation {
                return true
            }
            return hostInbound.enqueue(msg)
        }
        await gateway.publishPolicyUpdate(viewerID: "v-bpfail")

        // Open 4 streams without draining their local sockets; each consumes 256 KiB => 1 MiB total pair budget!
        var deadClientConns: [NWConnection] = []
        defer {
            for c in deadClientConns {
                c.cancel()
            }
        }
        for _ in 0..<4 {
            let conn = try await openAuthenticatedHTTPConnectSocket(
                port: port,
                target: "api.openai.com:443",
                auth: "ctrlx:\(password)",
                queue: testQueue
            )
            deadClientConns.append(conn)
        }

        // Wait until Host A has saturated the full 1 MiB pair budget across the 4 streams!
        for _ in 0..<200 {
            let h = await gateway.diagnostics(for: "v-bpfail")
            if h?.activeStreams == 4, h?.pairUnackedPeerBytes == EgressLimits.maxPairInFlightBytes {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let saturated = await gateway.diagnostics(for: "v-bpfail")
        #expect(saturated?.activeStreams == 4)
        #expect(saturated?.pairUnackedPeerBytes == EgressLimits.maxPairInFlightBytes)

        // Open a 5th healthy stream; while all 4 dead streams hold 1 MiB, simulate OS TCP keepalive
        // `.failed` transitions on all 4 parked streams (with ZERO reverse writes!).
        blockWindowUpdates.set(false)
        let healthyConn = try await openAuthenticatedHTTPConnectSocket(
            port: port,
            target: "healthy.openai.com:443",
            auth: "ctrlx:\(password)",
            queue: testQueue
        )
        defer { healthyConn.cancel() }

        for stream in failingStreams.all() {
            stream.triggerFailure()
        }

        // All 4 failed streams and their 1 MiB credit MUST be released on BOTH Host A and Host B!
        for _ in 0..<150 {
            let h = await gateway.diagnostics(for: "v-bpfail")
            let p = await proxy.diagnostics()
            if h?.activeStreams == 1, h?.pairUnackedPeerBytes == 0, p.activeStreams == 1 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let afterFailureHost = await gateway.diagnostics(for: "v-bpfail")
        let afterFailureProxy = await proxy.diagnostics()
        #expect(afterFailureHost?.activeStreams == 1)
        #expect(afterFailureHost?.pairUnackedPeerBytes == 0)
        #expect(afterFailureProxy.activeStreams == 1)

        // And the 5th healthy stream immediately echoes data!
        let probe = Data("budget-freed-after-keepalive-failure".utf8)
        #expect(try await echoPayload(probe, over: healthyConn) == probe)
    }

    @Test("Review #3 (256-stream): Bulk closes and post-stop detached flush run with bounded concurrency under delayed ACKs and never starve healthy windowUpdates")
    func bulkCloseAndImmediateRestartFlushConcurrentlyUnderDelayedRelayACK() async throws {
        let password = "bulk-close-parallel-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.bulkclose")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        defer { Task { await gateway.shutdownAll() } }

        let sharedSequence = EgressStreamIDSequence()
        let epoch = UUID()
        let epochAlive = ToggleBox(true)
        let activeProxy = ProxyRouterBox(LocalEgressProxy(hostID: "placeholder", port: 0, password: password))

        let hostInbound = await gateway.attachViewer(viewerID: "v-bulkclose", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            await activeProxy.forward(epoch: msgEpoch, message: msg)
            return true
        }

        // Phase 1: Open 48 tunnels on proxy1, stop proxy1 under a 50 ms forwarding-ACK delay per `.close`
        // (serial flush would take 48 * 50 ms = 2,400 ms!), immediately start proxy2 on the SAME live Relay
        // epoch, and verify all 48 remote closes complete well under 1.2 s (16-way parallel ~150-300 ms)
        // while proxy2 immediately serves fresh traffic.
        let proxy1 = LocalEgressProxy(
            hostID: "host-bulkclose-1",
            port: 0,
            username: "ctrlx",
            password: password,
            streamIDSequence: sharedSequence
        )
        let port1 = try await proxy1.start()
        activeProxy.set(proxy1)
        let closeDelayActive = ToggleBox(false)
        final class PeakTracker: @unchecked Sendable {
            private let lock = NSLock()
            var active = 0
            var peak = 0
            func enter() {
                lock.withLock {
                    active += 1
                    peak = max(peak, active)
                }
            }

            func leave() {
                lock.withLock { active -= 1 }
            }
        }
        let closeConcurrencyPeak = PeakTracker()

        _ = await proxy1.attachRemoteSession(
            epoch: epoch,
            authorized: true,
            isEpochCurrent: { _ in epochAlive.get() }
        ) { msg, _ in
            if closeDelayActive.get(), case .close = msg.operation {
                closeConcurrencyPeak.enter()
                try? await Task.sleep(for: .milliseconds(50))
                closeConcurrencyPeak.leave()
            }
            return hostInbound.enqueue(msg)
        }

        let bulkCount = 48
        var conns1: [NWConnection] = []
        conns1.reserveCapacity(bulkCount)
        defer {
            for c in conns1 {
                c.cancel()
            }
        }
        for _ in 0..<bulkCount {
            let conn = try await openAuthenticatedHTTPConnectSocket(
                port: port1,
                target: "api.openai.com:443",
                auth: "ctrlx:\(password)",
                queue: testQueue
            )
            conns1.append(conn)
        }
        #expect(await gateway.diagnostics(for: "v-bulkclose")?.activeStreams == bulkCount)

        // Enable 50 ms per-close forwarding ACK delay and stop proxy1, then immediately start proxy2!
        closeDelayActive.set(true)
        let stopStart = ContinuousClock.now
        await proxy1.stop()

        let proxy2 = LocalEgressProxy(
            hostID: "host-bulkclose-2",
            port: 0,
            username: "ctrlx",
            password: password,
            streamIDSequence: sharedSequence
        )
        let port2 = try await proxy2.start()
        defer { Task { await proxy2.stop() } }
        activeProxy.set(proxy2)
        _ = await proxy2.attachRemoteSession(
            epoch: epoch,
            authorized: true,
            isEpochCurrent: { _ in epochAlive.get() }
        ) { msg, _ in
            if closeDelayActive.get(), case .close = msg.operation {
                closeConcurrencyPeak.enter()
                try? await Task.sleep(for: .milliseconds(50))
                closeConcurrencyPeak.leave()
            }
            return hostInbound.enqueue(msg)
        }

        // Wait for Host A to release all 48 old streams from proxy1!
        for _ in 0..<200 {
            if await gateway.diagnostics(for: "v-bulkclose")?.activeStreams == 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let elapsed = stopStart.duration(to: .now)
        #expect(await gateway.diagnostics(for: "v-bulkclose")?.activeStreams == 0)
        // Serial 48 × 50 ms would be >= 2,400 ms; bounded 16-way parallel flush completes far faster!
        #expect(elapsed < .milliseconds(1_200))
        #expect(closeConcurrencyPeak.peak >= 8)
        #expect(closeConcurrencyPeak.peak <= EgressLimits.maxInFlightControlFlushes)

        // Immediately tunnel traffic through proxy2 on the SAME live Relay epoch!
        let freshPayload = Data("immediate-restart-after-bulk-close".utf8)
        #expect(try await httpConnectEcho(port: port2, target: "api.openai.com:443", auth: "ctrlx:\(password)", payload: freshPayload, queue: testQueue) == freshPayload)

        // Phase 2: Also verify live `startControlFlushIfNeeded` on BOTH peers:
        // (a) LocalEgressProxy flushes 32 simultaneous stream closes concurrently under 50 ms ACK delay
        //     (< 900 ms vs 1,600 ms serial) while preserving a fair share for a healthy stream's idle `windowUpdate`;
        // (b) HostEgressGateway flushes 32 simultaneous outbound closes concurrently under 50 ms ACK delay.
        closeDelayActive.set(false)
        let hostCloseDelayActive = ToggleBox(false)
        let hostCloseConcurrencyPeak = PeakTracker()
        let hostEpoch = UUID()
        let closeableGatewayStreams = CloseableStreamCollector()

        final class CloseableStreamCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var gates: [AsyncGate] = []
            func append(_ gate: AsyncGate) {
                lock.withLock { gates.append(gate) }
            }

            func triggerAllEOF() async {
                let list = lock.withLock { gates }
                for gate in list {
                    await gate.open()
                }
            }
        }

        final class GateEOFOutboundStream: EgressOutboundStream, @unchecked Sendable {
            private let eofGate: AsyncGate
            init(eofGate: AsyncGate) {
                self.eofGate = eofGate
            }

            func read(maxBytes _: Int) async throws -> EgressReadResult {
                await eofGate.wait()
                return EgressReadResult(data: Data(), isEOF: true)
            }

            func write(_: Data) async throws { }
            func close() async {
                await eofGate.open()
            }
        }

        var conns2: [NWConnection] = []
        conns2.reserveCapacity(32)
        defer {
            for c in conns2 {
                c.cancel()
            }
        }
        for _ in 0..<32 {
            let conn = try await openAuthenticatedHTTPConnectSocket(
                port: port2,
                target: "api.openai.com:443",
                auth: "ctrlx:\(password)",
                queue: testQueue
            )
            conns2.append(conn)
        }
        // Keep a 33rd healthy stream alive alongside the 32 bulk closes and send < 64 KiB so
        // its idle `windowUpdate` runs during the bulk close burst without being starved.
        let healthyConn = try await openAuthenticatedHTTPConnectSocket(
            port: port2,
            target: "api.openai.com:443",
            auth: "ctrlx:\(password)",
            queue: testQueue
        )
        defer { healthyConn.cancel() }
        let smallPayload = Data(repeating: 0x42, count: 8_192)
        #expect(try await echoPayload(smallPayload, over: healthyConn) == smallPayload)
        #expect(await gateway.diagnostics(for: "v-bulkclose")?.activeStreams == 33)

        closeDelayActive.set(true)
        let liveCloseStart = ContinuousClock.now
        for c in conns2 {
            c.cancel()
        }
        conns2.removeAll()
        for _ in 0..<200 {
            let diag = await gateway.diagnostics(for: "v-bulkclose")
            if diag?.activeStreams == 1, diag?.pairUnackedPeerBytes == 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let liveCloseElapsed = liveCloseStart.duration(to: .now)
        #expect(await gateway.diagnostics(for: "v-bulkclose")?.activeStreams == 1)
        #expect(await gateway.diagnostics(for: "v-bulkclose")?.pairUnackedPeerBytes == 0)
        #expect(liveCloseElapsed < .milliseconds(900))
        #expect(try await echoPayload(Data("healthy-after-live-bulk-close".utf8), over: healthyConn) == Data("healthy-after-live-bulk-close".utf8))
        epochAlive.set(false)

        // Phase 3: Verify HostEgressGateway's own `startControlFlushIfNeeded` flushes 32 simultaneous
        // remote EOF closes concurrently under 50 ms ACK delay (< 900 ms vs 1,600 ms serial).
        let hostFlushGateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                let gate = AsyncGate()
                closeableGatewayStreams.append(gate)
                return GateEOFOutboundStream(eofGate: gate)
            }
        )
        let hostFlushProxy = LocalEgressProxy(hostID: "host-flush-3", port: 0, username: "ctrlx", password: password)
        let hostFlushPort = try await hostFlushProxy.start()
        defer {
            Task {
                await hostFlushProxy.stop()
                await hostFlushGateway.shutdownAll()
            }
        }
        let hostFlushInbound = await hostFlushGateway.attachViewer(viewerID: "v-hostflush", epoch: hostEpoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            if hostCloseDelayActive.get(), case .close = msg.operation {
                hostCloseConcurrencyPeak.enter()
                try? await Task.sleep(for: .milliseconds(50))
                hostCloseConcurrencyPeak.leave()
            }
            await hostFlushProxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await hostFlushProxy.attachRemoteSession(epoch: hostEpoch, authorized: true) { msg, _ in
            hostFlushInbound.enqueue(msg)
        }
        var conns3: [NWConnection] = []
        conns3.reserveCapacity(32)
        defer {
            for c in conns3 {
                c.cancel()
            }
        }
        for _ in 0..<32 {
            let conn = try await openAuthenticatedHTTPConnectSocket(
                port: hostFlushPort,
                target: "api.openai.com:443",
                auth: "ctrlx:\(password)",
                queue: testQueue
            )
            conns3.append(conn)
        }
        #expect(await hostFlushProxy.diagnostics().activeStreams == 32)
        hostCloseDelayActive.set(true)
        let hostCloseStart = ContinuousClock.now
        await closeableGatewayStreams.triggerAllEOF()
        for _ in 0..<200 {
            if await hostFlushProxy.diagnostics().activeStreams == 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let hostCloseElapsed = hostCloseStart.duration(to: .now)
        #expect(await hostFlushProxy.diagnostics().activeStreams == 0)
        #expect(hostCloseElapsed < .milliseconds(900))
        #expect(hostCloseConcurrencyPeak.peak >= 8)
        #expect(hostCloseConcurrencyPeak.peak <= EgressLimits.maxInFlightControlFlushes)
    }

    @Test("Review #3①: Immediate same-epoch restart at full stream capacity (48/48) coordinates detached close drain without streamLimitExceeded")
    func fullCapacitySameEpochRestartCoordinatesDrainWithoutStreamLimitExceeded() async throws {
        let password = "full-capacity-restart-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.fullrestart")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        let cap = 48
        let customLimits = EgressFlowLimits(maxConcurrentStreams: cap)
        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            flowLimits: customLimits,
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        defer { Task { await gateway.shutdownAll() } }

        let sharedSequence = EgressStreamIDSequence()
        let epoch = UUID()
        let epochAlive = ToggleBox(true)
        let closeDelayActive = ToggleBox(false)
        let streamLimitRejects = CounterBox()
        let activeProxy = ProxyRouterBox(LocalEgressProxy(hostID: "placeholder", port: 0, password: password))

        let hostInbound = await gateway.attachViewer(viewerID: "v-fullrestart", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            if case let .openAck(_, false, _, reason) = msg.operation, reason == .streamLimitExceeded {
                streamLimitRejects.increment()
            }
            await activeProxy.forward(epoch: msgEpoch, message: msg)
            return true
        }

        let proxy1 = LocalEgressProxy(
            hostID: "host-fullrestart-1",
            port: 0,
            username: "ctrlx",
            password: password,
            flowLimits: customLimits,
            streamIDSequence: sharedSequence
        )
        let port1 = try await proxy1.start()
        activeProxy.set(proxy1)
        _ = await proxy1.attachRemoteSession(
            epoch: epoch,
            authorized: true,
            isEpochCurrent: { _ in epochAlive.get() }
        ) { msg, _ in
            if closeDelayActive.get(), case .close = msg.operation {
                try? await Task.sleep(for: .milliseconds(50))
            }
            return hostInbound.enqueue(msg)
        }

        // Saturate 100% of both peers' stream capacity (48 / 48).
        var oldConns: [NWConnection] = []
        oldConns.reserveCapacity(cap)
        defer {
            for c in oldConns {
                c.cancel()
            }
        }
        for _ in 0..<cap {
            let conn = try await openAuthenticatedHTTPConnectSocket(
                port: port1,
                target: "api.openai.com:443",
                auth: "ctrlx:\(password)",
                queue: testQueue
            )
            oldConns.append(conn)
        }
        #expect(await gateway.diagnostics(for: "v-fullrestart")?.activeStreams == cap)

        // Enable 50 ms `.close` ACK delay, stop proxy1, and WITHOUT waiting for Host A to drain,
        // immediately start proxy2 on the SAME live epoch and fire 32 concurrent CONNECTs!
        closeDelayActive.set(true)
        await proxy1.stop()
        #expect(sharedSequence.pendingDetachedCloseCount(for: epoch) > 0)

        let proxy2 = LocalEgressProxy(
            hostID: "host-fullrestart-2",
            port: 0,
            username: "ctrlx",
            password: password,
            flowLimits: customLimits,
            streamIDSequence: sharedSequence
        )
        let port2 = try await proxy2.start()
        defer { Task { await proxy2.stop() } }
        activeProxy.set(proxy2)
        _ = await proxy2.attachRemoteSession(
            epoch: epoch,
            authorized: true,
            isEpochCurrent: { _ in epochAlive.get() }
        ) { msg, _ in
            if closeDelayActive.get(), case .close = msg.operation {
                try? await Task.sleep(for: .milliseconds(50))
            }
            return hostInbound.enqueue(msg)
        }

        let newConns: [NWConnection] = try await withThrowingTaskGroup(of: NWConnection.self) { group in
            for i in 0..<32 {
                group.addTask {
                    let conn = try await openAuthenticatedHTTPConnectSocket(
                        port: port2,
                        target: "api.openai.com:443",
                        auth: "ctrlx:\(password)",
                        queue: testQueue
                    )
                    let payload = Data("restarted-stream-\(i)".utf8)
                    let echoed = try await echoPayload(payload, over: conn)
                    guard echoed == payload else {
                        conn.cancel()
                        throw EgressConnectionError.failed("Echo mismatch on restarted stream \(i)")
                    }
                    return conn
                }
            }
            var list: [NWConnection] = []
            list.reserveCapacity(32)
            for try await conn in group {
                list.append(conn)
            }
            return list
        }
        defer {
            for c in newConns {
                c.cancel()
            }
        }

        #expect(newConns.count == 32)
        #expect(streamLimitRejects.value == 0)

        // Wait for all remaining detached closes to finish, then verify a genuine 49th stream
        // over the 48-stream cap still fails closed immediately with HTTP 503 (no stall).
        for _ in 0..<100 where sharedSequence.pendingDetachedCloseCount(for: epoch) > 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(sharedSequence.pendingDetachedCloseCount(for: epoch) == 0)
        #expect(await gateway.diagnostics(for: "v-fullrestart")?.activeStreams == 32)

        var fillConns: [NWConnection] = []
        defer {
            for c in fillConns {
                c.cancel()
            }
        }
        for _ in 0..<(cap - 32) {
            let conn = try await openAuthenticatedHTTPConnectSocket(
                port: port2,
                target: "api.openai.com:443",
                auth: "ctrlx:\(password)",
                queue: testQueue
            )
            fillConns.append(conn)
        }
        let overflowStart = ContinuousClock.now
        let overflow = try await rawHTTPConnect(port: port2, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        #expect(overflow.statusLine.contains("503"))
        #expect(overflowStart.duration(to: .now) < .milliseconds(500))
        epochAlive.set(false)
    }

    @Test("Review #3②: Round-robin control cursor prevents high-numbered stream windowUpdate starvation across 20 active small-packet streams")
    func idleWindowUpdateRoundRobinPreventsHighStreamIDStarvation() async throws {
        let password = "round-robin-window-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.rrwindow")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        // Use a 64 KiB stream window with a 128 KiB direct threshold so 100% of credit return
        // goes through the idle `pendingWindowUpdates` control batch (`maxInFlightControlFlushes = 16`).
        // Sending 12 × 8 KiB = 96 KiB (> 64 KiB window) across 20 streams simultaneously would
        // hard-deadlock streams 17..20 under fixed ascending `streamID` sorting!
        let limits = EgressFlowLimits(
            maxConcurrentStreams: 32,
            maxPairInFlightBytes: 4 * 1_024 * 1_024,
            maxPairInFlightMessages: 256,
            defaultStreamWindowBytes: 64 * 1_024,
            windowUpdateThresholdBytes: 128 * 1_024
        )

        final class WindowCounterMap: @unchecked Sendable {
            private let lock = NSLock()
            private var counts: [UInt32: Int] = [:]
            func record(_ streamID: UInt32) {
                lock.withLock { counts[streamID, default: 0] += 1 }
            }

            func count(for streamID: UInt32) -> Int {
                lock.withLock { counts[streamID] ?? 0 }
            }
        }

        let hostWindowCounts = WindowCounterMap()
        let proxyWindowCounts = WindowCounterMap()
        let delayWindowAcks = ToggleBox(false)

        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            flowLimits: limits,
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        let proxy = LocalEgressProxy(
            hostID: "host-rrwindow",
            port: 0,
            username: "ctrlx",
            password: password,
            flowLimits: limits
        )
        let port = try await proxy.start()
        defer {
            Task {
                await proxy.stop()
                await gateway.shutdownAll()
            }
        }

        let epoch = UUID()
        let hostInbound = await gateway.attachViewer(viewerID: "v-rrwindow", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            if case let .windowUpdate(streamID, _) = msg.operation {
                hostWindowCounts.record(streamID)
                if delayWindowAcks.get() {
                    try? await Task.sleep(for: .milliseconds(45))
                }
            }
            await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await proxy.attachRemoteSession(epoch: epoch, authorized: true) { msg, _ in
            if case let .windowUpdate(streamID, _) = msg.operation {
                proxyWindowCounts.record(streamID)
                if delayWindowAcks.get() {
                    try? await Task.sleep(for: .milliseconds(45))
                }
            }
            return hostInbound.enqueue(msg)
        }
        await gateway.publishPolicyUpdate(viewerID: "v-rrwindow")

        let streamCount = 20
        var conns: [NWConnection] = []
        conns.reserveCapacity(streamCount)
        defer {
            for c in conns {
                c.cancel()
            }
        }
        for _ in 0..<streamCount {
            let conn = try await openAuthenticatedHTTPConnectSocket(
                port: port,
                target: "api.openai.com:443",
                auth: "ctrlx:\(password)",
                queue: testQueue
            )
            conns.append(conn)
        }
        #expect(await gateway.diagnostics(for: "v-rrwindow")?.activeStreams == streamCount)

        // Pace 12 rounds of 8 KiB (96 KiB total > 64 KiB per-stream window) every 35 ms (> 25 ms
        // idle flush delay) while `.windowUpdate` ACKs take 45 ms so low-numbered streams 1..16
        // continuously re-accumulate credit before each batch finishes!
        delayWindowAcks.set(true)
        let chunk = Data(repeating: 0x6B, count: 8_192)
        for round in 0..<12 {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (index, conn) in conns.enumerated() {
                    group.addTask {
                        let echoed = try await echoPayload(chunk, over: conn)
                        guard echoed == chunk else {
                            throw EgressConnectionError.failed("Echo mismatch on stream \(index + 1) round \(round)")
                        }
                    }
                }
                try await group.waitForAll()
            }
            try? await Task.sleep(for: .milliseconds(35))
        }

        // Wait briefly for final idle window flushes to settle, then verify high-numbered streams 17..20
        // received multiple windowUpdates on BOTH Host A and Host B (zero starvation).
        for _ in 0..<100 {
            let h = await gateway.diagnostics(for: "v-rrwindow")
            let p = await proxy.diagnostics()
            if h?.pairUnackedPeerBytes == 0, p.pairUnackedPeerBytes == 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        for streamID in UInt32(17)...UInt32(streamCount) {
            #expect(hostWindowCounts.count(for: streamID) >= 2)
            #expect(proxyWindowCounts.count(for: streamID) >= 2)
        }
        #expect(await gateway.diagnostics(for: "v-rrwindow")?.pairUnackedPeerBytes == 0)
        #expect(await proxy.diagnostics().pairUnackedPeerBytes == 0)
    }

    @Test("Review #3①-A: Closing a short-lived stream on restarted proxy while its .close ACK is paused never admits a queued stream early or triggers streamLimitExceeded")
    func shortLivedCloseDuringDrainWaitsForLiveCloseDeliveryWithoutStreamLimitExceeded() async throws {
        let password = "live-close-drain-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.liveclosedrain")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        let customLimits = EgressFlowLimits(maxConcurrentStreams: 2)
        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            flowLimits: customLimits,
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        defer { Task { await gateway.shutdownAll() } }

        let sharedSequence = EgressStreamIDSequence()
        let epoch = UUID()
        let epochAlive = ToggleBox(true)
        let streamLimitRejects = CounterBox()
        let stream4OpenSent = ToggleBox(false)
        let stream2CloseGate = AsyncGate()
        let stream3CloseEntered = AsyncGate()
        let stream3CloseRelease = AsyncGate()
        let activeProxy = ProxyRouterBox(LocalEgressProxy(hostID: "placeholder", port: 0, password: password))

        let hostInbound = await gateway.attachViewer(viewerID: "v-liveclose", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            if case let .openAck(_, false, _, reason) = msg.operation, reason == .streamLimitExceeded {
                streamLimitRejects.increment()
            }
            await activeProxy.forward(epoch: msgEpoch, message: msg)
            return true
        }

        // Step 1: Saturate cap = 2 on proxy1 (streams 1 & 2), then stop proxy1 with stream 2's `.close` paused.
        let proxy1 = LocalEgressProxy(
            hostID: "host-liveclose-1",
            port: 0,
            username: "ctrlx",
            password: password,
            flowLimits: customLimits,
            streamIDSequence: sharedSequence
        )
        let port1 = try await proxy1.start()
        activeProxy.set(proxy1)
        _ = await proxy1.attachRemoteSession(
            epoch: epoch,
            authorized: true,
            isEpochCurrent: { _ in epochAlive.get() }
        ) { msg, _ in
            if case .close(2, _) = msg.operation {
                await stream2CloseGate.wait()
            }
            return hostInbound.enqueue(msg)
        }

        let conn1 = try await openAuthenticatedHTTPConnectSocket(port: port1, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        let conn2 = try await openAuthenticatedHTTPConnectSocket(port: port1, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        defer {
            conn1.cancel()
            conn2.cancel()
        }
        #expect(await gateway.diagnostics(for: "v-liveclose")?.activeStreams == 2)

        await proxy1.stop()
        // Wait until stream 1's detached close finishes while stream 2 remains paused (`pending == 1`).
        for _ in 0..<100 {
            if sharedSequence.pendingDetachedCloseCount(for: epoch) == 1, await gateway.diagnostics(for: "v-liveclose")?.activeStreams == 1 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(sharedSequence.pendingDetachedCloseCount(for: epoch) == 1)
        #expect(await gateway.diagnostics(for: "v-liveclose")?.activeStreams == 1)

        // Step 2: Start proxy2 on the SAME epoch; open stream 3 (Host A now holds streams 2 & 3 = 2/2).
        let proxy2 = LocalEgressProxy(
            hostID: "host-liveclose-2",
            port: 0,
            username: "ctrlx",
            password: password,
            flowLimits: customLimits,
            streamIDSequence: sharedSequence
        )
        let port2 = try await proxy2.start()
        defer {
            Task {
                await stream2CloseGate.open()
                await stream3CloseRelease.open()
                await proxy2.stop()
            }
        }
        activeProxy.set(proxy2)
        _ = await proxy2.attachRemoteSession(
            epoch: epoch,
            authorized: true,
            isEpochCurrent: { _ in epochAlive.get() }
        ) { msg, _ in
            if case .open(4, _, _, _) = msg.operation {
                stream4OpenSent.set(true)
            }
            if case .close(3, _) = msg.operation {
                await stream3CloseEntered.open()
                await stream3CloseRelease.wait()
            }
            return hostInbound.enqueue(msg)
        }

        let conn3 = try await openAuthenticatedHTTPConnectSocket(port: port2, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        defer { conn3.cancel() }
        #expect(await gateway.diagnostics(for: "v-liveclose")?.activeStreams == 2)

        // Start stream 4 -> must park waiting for a remote slot while Host A holds {2, 3}.
        let conn4Task = Task {
            try await openAuthenticatedHTTPConnectSocket(port: port2, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        }
        for _ in 0..<100 where await proxy2.pendingDrainAdmissionCount() < 1 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await proxy2.pendingDrainAdmissionCount() == 1)
        #expect(stream4OpenSent.get() == false)

        // Step 3: Close stream 3 while its `.close(3)` control ACK is paused on `stream3CloseRelease`.
        conn3.cancel()
        try await stream3CloseEntered.wait(timeout: .seconds(2))
        try? await Task.sleep(for: .milliseconds(60))

        // Stream 4 MUST NOT have sent `.open(4)` before `.close(3)` finished delivering to Host A!
        #expect(stream4OpenSent.get() == false)
        #expect(streamLimitRejects.value == 0)
        #expect(await gateway.diagnostics(for: "v-liveclose")?.activeStreams == 2)

        // Step 4: Release `.close(3)` -> Host A releases stream 3, proxy2 wakes stream 4, stream 4 succeeds with 0 rejects!
        await stream3CloseRelease.open()
        let conn4 = try await conn4Task.value
        defer { conn4.cancel() }
        let payload = Data("stream-4-after-live-close-ack".utf8)
        #expect(try await echoPayload(payload, over: conn4) == payload)
        #expect(streamLimitRejects.value == 0)

        await stream2CloseGate.open()
        for _ in 0..<100 where sharedSequence.pendingDetachedCloseCount(for: epoch) > 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(sharedSequence.pendingDetachedCloseCount(for: epoch) == 0)
        epochAlive.set(false)
    }

    @Test("Review #3①-B: Drain admission queue enforces maxConcurrentStreams during paused closes and immediately rejects over-limit HTTP 503 and SOCKS5 0x01")
    func drainAdmissionQueueEnforcesConcurrentLimitDuringPausedCloses() async throws {
        let password = "bounded-drain-wait-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.boundeddrain")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        let cap = 48
        let customLimits = EgressFlowLimits(maxConcurrentStreams: cap)
        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            flowLimits: customLimits,
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        defer { Task { await gateway.shutdownAll() } }

        let sharedSequence = EgressStreamIDSequence()
        let epoch = UUID()
        let epochAlive = ToggleBox(true)
        let pauseAllOldCloses = AsyncGate()
        let streamLimitRejects = CounterBox()
        let activeProxy = ProxyRouterBox(LocalEgressProxy(hostID: "placeholder", port: 0, password: password))

        let hostInbound = await gateway.attachViewer(viewerID: "v-boundeddrain", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            if case let .openAck(_, false, _, reason) = msg.operation, reason == .streamLimitExceeded {
                streamLimitRejects.increment()
            }
            await activeProxy.forward(epoch: msgEpoch, message: msg)
            return true
        }

        // Fill all 48 streams on proxy1, then stop proxy1 with ALL 48 detached closes paused.
        let proxy1 = LocalEgressProxy(
            hostID: "host-boundeddrain-1",
            port: 0,
            username: "ctrlx",
            password: password,
            flowLimits: customLimits,
            streamIDSequence: sharedSequence
        )
        let port1 = try await proxy1.start()
        activeProxy.set(proxy1)
        _ = await proxy1.attachRemoteSession(
            epoch: epoch,
            authorized: true,
            isEpochCurrent: { _ in epochAlive.get() }
        ) { msg, _ in
            if case .close = msg.operation {
                await pauseAllOldCloses.wait()
            }
            return hostInbound.enqueue(msg)
        }

        var oldConns: [NWConnection] = []
        oldConns.reserveCapacity(cap)
        defer {
            for c in oldConns {
                c.cancel()
            }
        }
        for _ in 0..<cap {
            let conn = try await openAuthenticatedHTTPConnectSocket(
                port: port1,
                target: "api.openai.com:443",
                auth: "ctrlx:\(password)",
                queue: testQueue
            )
            oldConns.append(conn)
        }
        #expect(await gateway.diagnostics(for: "v-boundeddrain")?.activeStreams == cap)

        await proxy1.stop()
        #expect(sharedSequence.pendingDetachedCloseCount(for: epoch) == cap)

        // Start proxy2 while all 48 old closes remain paused, and queue 48 authenticated CONNECTs.
        let proxy2 = LocalEgressProxy(
            hostID: "host-boundeddrain-2",
            port: 0,
            username: "ctrlx",
            password: password,
            flowLimits: customLimits,
            streamIDSequence: sharedSequence
        )
        let port2 = try await proxy2.start()
        defer {
            Task {
                await pauseAllOldCloses.open()
                await proxy2.stop()
            }
        }
        activeProxy.set(proxy2)
        _ = await proxy2.attachRemoteSession(
            epoch: epoch,
            authorized: true,
            isEpochCurrent: { _ in epochAlive.get() }
        ) { msg, _ in
            hostInbound.enqueue(msg)
        }

        let waitingTasks: [Task<NWConnection, Error>] = (0..<cap).map { _ in
            Task {
                try await openAuthenticatedHTTPConnectSocket(
                    port: port2,
                    target: "api.openai.com:443",
                    auth: "ctrlx:\(password)",
                    queue: testQueue
                )
            }
        }
        defer {
            for t in waitingTasks {
                t.cancel()
            }
        }

        // Wait until all 48 requests occupy the bounded admission wait budget.
        for _ in 0..<200 where await proxy2.pendingDrainAdmissionCount() < cap {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await proxy2.pendingDrainAdmissionCount() == cap)

        // While ALL 48 old closes are still paused, the 49th HTTP CONNECT and 50th SOCKS5 CONNECT
        // MUST be rejected immediately with HTTP 503 and SOCKS5 0x01 (not queued!).
        let rejectStart = ContinuousClock.now
        let httpOverflow = try await rawHTTPConnect(port: port2, target: "api.openai.com:443", auth: "ctrlx:\(password)", queue: testQueue)
        let socksOverflow = try await rawSOCKS5Connect(
            port: port2,
            host: "api.openai.com",
            targetPort: 443,
            username: "ctrlx",
            password: password,
            queue: testQueue
        )
        #expect(rejectStart.duration(to: .now) < .milliseconds(500))
        #expect(httpOverflow.statusLine.contains("503"))
        #expect(socksOverflow.replyCode == 0x01)
        #expect(await proxy2.pendingDrainAdmissionCount() == cap)

        // Release all 48 paused closes -> all 48 queued CONNECTs promote cleanly with 0 Host A rejects!
        await pauseAllOldCloses.open()
        var promotedConns: [NWConnection] = []
        promotedConns.reserveCapacity(cap)
        defer {
            for c in promotedConns {
                c.cancel()
            }
        }
        for task in waitingTasks {
            let conn = try await task.value
            promotedConns.append(conn)
        }
        #expect(promotedConns.count == cap)
        #expect(streamLimitRejects.value == 0)
        #expect(await proxy2.pendingDrainAdmissionCount() == 0)
        #expect(await gateway.diagnostics(for: "v-boundeddrain")?.activeStreams == cap)
        let probe = Data("promoted-after-bounded-drain".utf8)
        #expect(try await echoPayload(probe, over: promotedConns[cap - 1]) == probe)
        epochAlive.set(false)
        for c in promotedConns {
            c.cancel()
        }
        await proxy2.stop()
        await gateway.shutdownAll()
        await echoServer.stop()
    }

    @Test("Review #3①-B (TCP RST): Local client TCP RST during drain wait releases pendingDrainAdmissions slot, allows replacement, and never sends remote .open")
    func clientTCPRSTDuringDrainWaitReleasesSlotAndSkipsRemoteOpen() async throws {
        let password = "rst-drain-release-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.rstdrain")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        let cap = 48
        let customLimits = EgressFlowLimits(maxConcurrentStreams: cap)
        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            flowLimits: customLimits,
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        defer { Task { await gateway.shutdownAll() } }

        let sharedSequence = EgressStreamIDSequence()
        let epoch = UUID()
        let epochAlive = ToggleBox(true)
        let pauseAllOldCloses = AsyncGate()
        let streamLimitRejects = CounterBox()
        let rstClientOpenCount = CounterBox()
        let replacementOpenCount = CounterBox()
        let activeProxy = ProxyRouterBox(LocalEgressProxy(hostID: "placeholder", port: 0, password: password))

        let hostInbound = await gateway.attachViewer(viewerID: "v-rstdrain", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            if case let .openAck(_, false, _, reason) = msg.operation, reason == .streamLimitExceeded {
                streamLimitRejects.increment()
            }
            await activeProxy.forward(epoch: msgEpoch, message: msg)
            return true
        }

        // Step 1: Saturate 48/48 on proxy1 and stop proxy1 with ALL 48 detached closes paused.
        let proxy1 = LocalEgressProxy(
            hostID: "host-rstdrain-1",
            port: 0,
            username: "ctrlx",
            password: password,
            flowLimits: customLimits,
            streamIDSequence: sharedSequence
        )
        let port1 = try await proxy1.start()
        activeProxy.set(proxy1)
        _ = await proxy1.attachRemoteSession(
            epoch: epoch,
            authorized: true,
            isEpochCurrent: { _ in epochAlive.get() }
        ) { msg, _ in
            if case .close = msg.operation {
                await pauseAllOldCloses.wait()
            }
            return hostInbound.enqueue(msg)
        }

        var oldConns: [NWConnection] = []
        oldConns.reserveCapacity(cap)
        defer {
            for c in oldConns {
                c.cancel()
            }
        }
        for _ in 0..<cap {
            let conn = try await openAuthenticatedHTTPConnectSocket(
                port: port1,
                target: "api.openai.com:443",
                auth: "ctrlx:\(password)",
                queue: testQueue
            )
            oldConns.append(conn)
        }
        #expect(await gateway.diagnostics(for: "v-rstdrain")?.activeStreams == cap)

        await proxy1.stop()
        #expect(sharedSequence.pendingDetachedCloseCount(for: epoch) == cap)

        // Step 2: Start proxy2 on the SAME live epoch; queue 47 regular CONNECTs + 1 raw BSD socket CONNECT.
        let proxy2 = LocalEgressProxy(
            hostID: "host-rstdrain-2",
            port: 0,
            username: "ctrlx",
            password: password,
            flowLimits: customLimits,
            streamIDSequence: sharedSequence
        )
        let port2 = try await proxy2.start()
        defer {
            Task {
                await pauseAllOldCloses.open()
                await proxy2.stop()
            }
        }
        activeProxy.set(proxy2)
        _ = await proxy2.attachRemoteSession(
            epoch: epoch,
            authorized: true,
            isEpochCurrent: { _ in epochAlive.get() }
        ) { msg, _ in
            if case let .open(_, host, _, _) = msg.operation {
                if host == "rst-client.openai.com" {
                    rstClientOpenCount.increment()
                } else if host == "replacement.openai.com" {
                    replacementOpenCount.increment()
                }
            }
            return hostInbound.enqueue(msg)
        }

        let regularTasks: [Task<NWConnection, Error>] = (0..<(cap - 1)).map { _ in
            Task {
                try await openAuthenticatedHTTPConnectSocket(
                    port: port2,
                    target: "api.openai.com:443",
                    auth: "ctrlx:\(password)",
                    queue: testQueue
                )
            }
        }
        defer {
            for t in regularTasks {
                t.cancel()
            }
        }

        // Open the 48th waiting client over a raw POSIX TCP socket so we can emit a guaranteed
        // wire-level TCP RST (`SO_LINGER { l_onoff = 1, l_linger = 0 }` + `close(fd)`).
        let rstFD = try openRawLoopbackConnectSocket(
            port: port2,
            target: "rst-client.openai.com:443",
            auth: "ctrlx:\(password)"
        )
        var rstClosed = false
        defer {
            if !rstClosed {
                _ = Darwin.close(rstFD)
            }
        }

        for _ in 0..<200 where await proxy2.pendingDrainAdmissionCount() < cap {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await proxy2.pendingDrainAdmissionCount() == cap)

        // Step 3: Trigger a real TCP RST on the 48th queued socket while Relay stays online and all old closes remain paused.
        var lingerOpt = Darwin.linger(l_onoff: 1, l_linger: 0)
        _ = Darwin.setsockopt(rstFD, SOL_SOCKET, SO_LINGER, &lingerOpt, socklen_t(MemoryLayout<Darwin.linger>.size))
        _ = Darwin.close(rstFD)
        rstClosed = true

        // Wait for the admission queue count to drop from 48 -> 47 promptly!
        for _ in 0..<100 where await proxy2.pendingDrainAdmissionCount() == cap {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await proxy2.pendingDrainAdmissionCount() == cap - 1)

        // Step 4: Replacement request MUST enter the freed 48th slot (not get 503).
        let replacementTask = Task {
            try await openAuthenticatedHTTPConnectSocket(
                port: port2,
                target: "replacement.openai.com:443",
                auth: "ctrlx:\(password)",
                queue: testQueue
            )
        }
        defer { replacementTask.cancel() }

        for _ in 0..<100 where await proxy2.pendingDrainAdmissionCount() < cap {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await proxy2.pendingDrainAdmissionCount() == cap)

        // Release all 48 paused closes -> 47 regular + 1 replacement succeed; RST client NEVER sends `.open`!
        await pauseAllOldCloses.open()
        var promotedConns: [NWConnection] = []
        promotedConns.reserveCapacity(cap)
        defer {
            for c in promotedConns {
                c.cancel()
            }
        }
        for task in regularTasks {
            let conn = try await task.value
            promotedConns.append(conn)
        }
        let replacementConn = try await replacementTask.value
        promotedConns.append(replacementConn)

        #expect(promotedConns.count == cap)
        #expect(rstClientOpenCount.value == 0)
        #expect(replacementOpenCount.value == 1)
        #expect(streamLimitRejects.value == 0)
        #expect(await proxy2.pendingDrainAdmissionCount() == 0)
        #expect(await gateway.diagnostics(for: "v-rstdrain")?.activeStreams == cap)
        let probe = Data("replacement-echo-after-client-rst".utf8)
        #expect(try await echoPayload(probe, over: replacementConn) == probe)
        epochAlive.set(false)
        for c in promotedConns {
            c.cancel()
        }
        await proxy2.stop()
        await gateway.shutdownAll()
        await echoServer.stop()
    }

    @Test("Review #3①-B (openSendGate RST): Client TCP RST while queued behind 32 in-flight .open permits releases pendingOpens + flow slot immediately and never sends .open")
    func clientTCPRSTWhileWaitingForOpenSendGateReleasesSlotAndSkipsOpen() async throws {
        let password = "rst-opengate-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.rstopengate")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        // Cap at 33 (= 32 openSendGate permits + 1 extra slot) so we verify BOTH `pendingOpens`
        // AND the `flow` slot are released immediately when the 33rd client resets.
        let gateCap = EgressLimits.maxInFlightOpenControls
        let totalCap = gateCap + 1
        let customLimits = EgressFlowLimits(maxConcurrentStreams: totalCap)
        let gateway = HostEgressGateway(
            policy: EgressGatewayPolicy(upstreamMode: .direct),
            flowLimits: customLimits,
            dnsResolver: { _, _ in .success(["142.250.190.46"]) },
            dialer: { _ in
                try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
            }
        )
        let proxy = LocalEgressProxy(
            hostID: "host-rstopengate",
            port: 0,
            username: "ctrlx",
            password: password,
            flowLimits: customLimits
        )
        let port = try await proxy.start()
        defer {
            Task {
                await proxy.stop()
                await gateway.shutdownAll()
            }
        }

        let epoch = UUID()
        let releaseFirst32Opens = AsyncGate()
        let pausedOpenCount = CounterBox()
        let rstOpenSentCount = CounterBox()
        let replacementOpenSentCount = CounterBox()

        let hostInbound = await gateway.attachViewer(viewerID: "v-rstopengate", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
            await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
            return true
        }
        _ = await proxy.attachRemoteSession(epoch: epoch, authorized: true) { msg, _ in
            if case let .open(_, host, _, _) = msg.operation {
                if host == "rst-open-gate.openai.com" {
                    rstOpenSentCount.increment()
                } else if host == "replacement-open-gate.openai.com" {
                    replacementOpenSentCount.increment()
                } else {
                    pausedOpenCount.increment()
                    await releaseFirst32Opens.wait()
                }
            }
            return hostInbound.enqueue(msg)
        }
        await gateway.publishPolicyUpdate(viewerID: "v-rstopengate")
        defer { Task { await releaseFirst32Opens.open() } }

        // Step 1: Saturate all 32 `openSendGate` permits with paused `.open` sends.
        let first32Tasks: [Task<NWConnection, Error>] = (0..<gateCap).map { _ in
            Task {
                try await openAuthenticatedHTTPConnectSocket(
                    port: port,
                    target: "api.openai.com:443",
                    auth: "ctrlx:\(password)",
                    queue: testQueue
                )
            }
        }
        defer {
            for t in first32Tasks {
                t.cancel()
            }
        }

        for _ in 0..<200 where pausedOpenCount.value < gateCap {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(pausedOpenCount.value == gateCap)
        #expect(await proxy.diagnostics().pendingOpens == gateCap)

        // Step 2: Launch the 33rd CONNECT over a raw BSD socket -> must queue behind `openSendGate` (`pendingOpens == 33`).
        let rstFD = try openRawLoopbackConnectSocket(
            port: port,
            target: "rst-open-gate.openai.com:443",
            auth: "ctrlx:\(password)"
        )
        var rstClosed = false
        defer {
            if !rstClosed {
                _ = Darwin.close(rstFD)
            }
        }

        for _ in 0..<100 where await proxy.diagnostics().pendingOpens < totalCap {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await proxy.diagnostics().pendingOpens == totalCap)
        #expect(rstOpenSentCount.value == 0)

        // Step 3: Trigger a real wire TCP RST on the 33rd client socket while all 32 permits stay paused.
        var lingerOpt = Darwin.linger(l_onoff: 1, l_linger: 0)
        _ = Darwin.setsockopt(rstFD, SOL_SOCKET, SO_LINGER, &lingerOpt, socklen_t(MemoryLayout<Darwin.linger>.size))
        _ = Darwin.close(rstFD)
        rstClosed = true

        // `pendingOpens` MUST drop promptly from 33 -> 32, and a 34th replacement request MUST acquire
        // the freed 33rd flow slot instead of receiving HTTP 503!
        for _ in 0..<100 where await proxy.diagnostics().pendingOpens == totalCap {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await proxy.diagnostics().pendingOpens == gateCap)

        let replacementTask = Task {
            try await openAuthenticatedHTTPConnectSocket(
                port: port,
                target: "replacement-open-gate.openai.com:443",
                auth: "ctrlx:\(password)",
                queue: testQueue
            )
        }
        defer { replacementTask.cancel() }

        for _ in 0..<100 where await proxy.diagnostics().pendingOpens < totalCap {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await proxy.diagnostics().pendingOpens == totalCap)

        // Step 4: Release the 32 paused `.open` permits -> 32 original + 1 replacement succeed; RST client NEVER sent `.open`!
        await releaseFirst32Opens.open()
        var openedConns: [NWConnection] = []
        openedConns.reserveCapacity(totalCap)
        defer {
            for c in openedConns {
                c.cancel()
            }
        }
        for task in first32Tasks {
            let conn = try await task.value
            openedConns.append(conn)
        }
        let replacementConn = try await replacementTask.value
        openedConns.append(replacementConn)

        #expect(openedConns.count == totalCap)
        #expect(rstOpenSentCount.value == 0)
        #expect(replacementOpenSentCount.value == 1)
        #expect(await proxy.diagnostics().pendingOpens == 0)
        #expect(await gateway.diagnostics(for: "v-rstopengate")?.activeStreams == totalCap)
        let probe = Data("replacement-echo-after-opengate-rst".utf8)
        #expect(try await echoPayload(probe, over: replacementConn) == probe)
        for c in openedConns {
            c.cancel()
        }
        await proxy.stop()
        await gateway.shutdownAll()
        await echoServer.stop()
    }

    @Test("Review #3①-B (clientDisconnected race): Interleaving stop() or resetForProtocolError() before .clientDisconnected resumes still notifies Host A and zeroes dials, streams, and credits")
    func clientDisconnectedInterleavedWithStopOrProtocolErrorStillClosesHostStream() async throws {
        let password = "client-disc-race-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.clientdiscrace")
        let echoServer = try await LoopbackEchoServer.start()
        defer { Task { await echoServer.stop() } }

        for useProtocolError in [false, true] {
            let dialEntered = AsyncGate()
            let dialRelease = AsyncGate()
            let pauseEntered = AsyncGate()
            let pauseRelease = AsyncGate()
            let closeDeliveryRelease = AsyncGate()
            let epochAlive = ToggleBox(true)
            let epoch = UUID()

            let gateway = HostEgressGateway(
                policy: EgressGatewayPolicy(upstreamMode: .direct),
                dnsResolver: { _, _ in .success(["142.250.190.46"]) },
                dialer: { _ in
                    await dialEntered.open()
                    await dialRelease.wait()
                    return try await EgressLiveDialer.dial(.directPinnedIP(ip: "127.0.0.1", port: echoServer.port), queue: testQueue)
                }
            )
            let proxy = LocalEgressProxy(
                hostID: "host-clientdiscrace-\(useProtocolError ? "proto" : "stop")",
                port: 0,
                username: "ctrlx",
                password: password
            )
            await proxy.setTestPauseHook { point in
                if case .beforeHandleClientDisconnected(1) = point {
                    await pauseEntered.open()
                    await pauseRelease.wait()
                }
            }
            let port = try await proxy.start()
            defer {
                Task {
                    await dialRelease.open()
                    await pauseRelease.open()
                    await closeDeliveryRelease.open()
                    epochAlive.set(false)
                    await proxy.stop()
                    await gateway.shutdownAll()
                }
            }

            let hostInbound = await gateway.attachViewer(viewerID: "v-clientdiscrace", epoch: epoch, authorized: true, publishPolicy: false) { msg, msgEpoch in
                await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: msg)
                return true
            }
            _ = await proxy.attachRemoteSession(
                epoch: epoch,
                authorized: true,
                isEpochCurrent: { _ in epochAlive.get() }
            ) { msg, _ in
                if case .close = msg.operation {
                    await closeDeliveryRelease.wait()
                }
                return hostInbound.enqueue(msg)
            }
            await gateway.publishPolicyUpdate(viewerID: "v-clientdiscrace")

            // Step 1: Send CONNECT so `.open(1)` is delivered to Host A and Host A holds a slow in-flight dial.
            let rstFD = try openRawLoopbackConnectSocket(
                port: port,
                target: "api.openai.com:443",
                auth: "ctrlx:\(password)"
            )
            var rstClosed = false
            defer {
                if !rstClosed {
                    _ = Darwin.close(rstFD)
                }
            }
            try await dialEntered.wait(timeout: .seconds(2))
            #expect(await gateway.diagnostics(for: "v-clientdiscrace")?.pendingDials == 1)
            #expect(await proxy.diagnostics().pendingOpens == 1)

            // Step 2: Client triggers TCP RST -> `completePendingOpen` removes `pendingOpens[1]` and
            // resumes `handleLocalClient`, which pauses right at `.beforeHandleClientDisconnected(1)`.
            var lingerOpt = Darwin.linger(l_onoff: 1, l_linger: 0)
            _ = Darwin.setsockopt(rstFD, SOL_SOCKET, SO_LINGER, &lingerOpt, socklen_t(MemoryLayout<Darwin.linger>.size))
            _ = Darwin.close(rstFD)
            rstClosed = true

            try await pauseEntered.wait(timeout: .seconds(2))
            #expect(await proxy.diagnostics().pendingOpens == 0)

            // Step 3: Interleave `stop()` or `resetForProtocolError()` BEFORE `.clientDisconnected` resumes!
            if useProtocolError {
                await proxy.resetForProtocolError(expectedEpoch: epoch)
            } else {
                await proxy.stop()
            }

            // Release `.clientDisconnected` continuation and allow `.close` delivery through Relay.
            await pauseRelease.open()
            await closeDeliveryRelease.open()

            // Step 4: Host A MUST receive `.close(1)` and zero pendingDials, activeStreams, and credits!
            for _ in 0..<150 {
                let h = await gateway.diagnostics(for: "v-clientdiscrace")
                if h?.pendingDials == 0, h?.activeStreams == 0, h?.pairUnackedPeerBytes == 0, h?.pairInFlightMessages == 0 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            let hostAfterClose = await gateway.diagnostics(for: "v-clientdiscrace")
            #expect(hostAfterClose?.pendingDials == 0)
            #expect(hostAfterClose?.activeStreams == 0)
            #expect(hostAfterClose?.pairUnackedPeerBytes == 0)
            #expect(hostAfterClose?.pairInFlightMessages == 0)

            // Even after releasing the slow dialer task, Host A must stay cleanly at 0 streams and 0 dials.
            await dialRelease.open()
            try? await Task.sleep(for: .milliseconds(30))
            let hostFinal = await gateway.diagnostics(for: "v-clientdiscrace")
            #expect(hostFinal?.pendingDials == 0)
            #expect(hostFinal?.activeStreams == 0)
            #expect(hostFinal?.pairUnackedPeerBytes == 0)
            #expect(hostFinal?.pairInFlightMessages == 0)
            epochAlive.set(false)
        }
    }

    @Test("Review #5: Immediate remote .data (and pre-active .eof) arriving between openAck and activateOpenedStream is buffered without loss for both HTTP CONNECT and SOCKS5")
    func preActiveFirstChunksPreservedForHTTPConnectAndSOCKS5() async throws {
        let password = "preactive-first-chunk-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.preactive")

        let chunk1 = Data(repeating: 0x11, count: 10 * 1_024)
        let chunk2 = Data(repeating: 0x22, count: 12 * 1_024)
        let chunk3 = Data(repeating: 0x33, count: 10 * 1_024)
        var expectedPayload = Data()
        expectedPayload.append(chunk1)
        expectedPayload.append(chunk2)
        expectedPayload.append(chunk3)
        let expectedHash = SHA256.hash(data: expectedPayload)

        enum Mode: CaseIterable {
            case httpConnect
            case socks5
            case httpConnectPreActiveEOF
        }

        for mode in Mode.allCases {
            let epoch = UUID()
            let pauseEntered = AsyncGate()
            let pauseRelease = AsyncGate()
            let proxy = LocalEgressProxy(
                hostID: "host-preactive-\(mode)",
                port: 0,
                username: "ctrlx",
                password: password
            )
            await proxy.setTestPauseHook { point in
                if case .beforeActivateStream(1) = point {
                    await pauseEntered.open()
                    await pauseRelease.wait()
                }
            }
            let port = try await proxy.start()
            defer {
                Task {
                    await pauseRelease.open()
                    await proxy.stop()
                }
            }

            _ = await proxy.attachRemoteSession(epoch: epoch, authorized: true) { msg, msgEpoch in
                if case let .open(streamID, _, _, _) = msg.operation {
                    Task {
                        // Deliver openAck(accepted: true), wait until `handleLocalClient` pauses at
                        // `.beforeActivateStream` (BEFORE `activateOpenedStream` & `activeStreams`),
                        // then immediately push 3 downstream `.data` chunks (plus `.eof` for sub-case 3).
                        await proxy.enqueueRemoteInbound(
                            epoch: msgEpoch,
                            message: EgressTunnelMessage(.openAck(
                                streamID: streamID,
                                accepted: true,
                                initialWindowBytes: EgressLimits.defaultStreamWindowBytes,
                                rejectReason: nil
                            ))
                        )
                        try? await pauseEntered.wait(timeout: .seconds(2))
                        await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: EgressTunnelMessage(.data(streamID: streamID, payload: chunk1)))
                        await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: EgressTunnelMessage(.data(streamID: streamID, payload: chunk2)))
                        await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: EgressTunnelMessage(.data(streamID: streamID, payload: chunk3)))
                        if mode == .httpConnectPreActiveEOF {
                            await proxy.enqueueRemoteInbound(epoch: msgEpoch, message: EgressTunnelMessage(.close(streamID: streamID, reason: .eof)))
                        }
                        // Give inbound consumer loop a brief moment to process all staged messages while still paused.
                        try? await Task.sleep(for: .milliseconds(30))
                        await pauseRelease.open()
                    }
                }
                return true
            }

            let conn: NWConnection
            var leftover = Data()
            switch mode {
            case .httpConnect,
                 .httpConnectPreActiveEOF:
                conn = try await connectLocal(port: port, queue: testQueue)
                let encoded = Data("ctrlx:\(password)".utf8).base64EncodedString()
                let req = "CONNECT api.openai.com:443 HTTP/1.1\r\nHost: api.openai.com:443\r\nProxy-Authorization: Basic \(encoded)\r\n\r\n"
                try await EgressConnectionIO.sendAll(Data(req.utf8), on: conn)
                let header = try await EgressConnectionIO.readHTTPHeaderBlock(from: conn, buffer: &leftover, maxBytes: 8_192)
                let firstLine = String(decoding: header, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
                #expect(firstLine.contains("200"))

            case .socks5:
                conn = try await connectLocal(port: port, queue: testQueue)
                try await socks5AuthPrefix(conn: conn, username: "ctrlx", password: password, buf: &leftover)
                let hostBytes = Array("api.openai.com".utf8)
                var req = Data([0x05, 0x01, 0x00, 0x03, UInt8(hostBytes.count)])
                req.append(contentsOf: hostBytes)
                req.append(UInt8((443 >> 8) & 0xFF))
                req.append(UInt8(443 & 0xFF))
                try await EgressConnectionIO.sendAll(req, on: conn)
                let reply = try await EgressConnectionIO.readExact(count: 10, from: conn, buffer: &leftover)
                #expect(reply[1] == 0x00)
            }
            defer { conn.cancel() }

            if mode == .httpConnectPreActiveEOF {
                var received = leftover
                var sawEOF = false
                while !sawEOF {
                    let read = try await EgressConnectionIO.receiveChunk(from: conn, minLength: 1, maxLength: 32_768)
                    if !read.data.isEmpty {
                        received.append(read.data)
                    }
                    if read.isEOF {
                        sawEOF = true
                    }
                }
                #expect(sawEOF == true)
                #expect(received.count == expectedPayload.count)
                #expect(SHA256.hash(data: received) == expectedHash)
                for _ in 0..<100 {
                    let d = await proxy.diagnostics()
                    if d.activeStreams == 0, d.drainingStreams == 0 {
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(10))
                }
                let diag = await proxy.diagnostics()
                #expect(diag.activeStreams == 0)
                #expect(diag.drainingStreams == 0)
            } else {
                let received = try await EgressConnectionIO.readExact(
                    count: expectedPayload.count,
                    from: conn,
                    buffer: &leftover,
                    maxChunk: 32_768
                )
                #expect(received.count == expectedPayload.count)
                #expect(SHA256.hash(data: received) == expectedHash)
            }

            conn.cancel()
            await proxy.stop()
        }
    }

    @Test("Review #6: Remote graceful .close(.eof) arriving during handshake reply owns draining without writeTask or socket truncation on slow consumer")
    func handshakeReplyGracefulEOFDrainsTailBytesAndCleanFINOnSlowConsumer() async throws {
        let password = "handshake-eof-drain-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.handshakeeof")

        // Build 3 MiB across 96 × 32 KiB chunks (< 256 writeChannel cap) to genuinely saturate
        // macOS loopback TCP send+receive buffers while the slow client has not started reading,
        // guaranteeing `drainingStreams == 1` remains active across `.afterHandshakeReply` resume.
        let chunkCount = 96
        let chunkSize = 32 * 1_024
        var chunks: [Data] = []
        var expectedPayload = Data()
        for i in 0..<chunkCount {
            let chunk = Data(repeating: UInt8(0x40 + (i % 26)), count: chunkSize)
            chunks.append(chunk)
            expectedPayload.append(chunk)
        }
        let expectedHash = SHA256.hash(data: expectedPayload)

        for useSOCKS5 in [false, true] {
            let epoch = UUID()
            let pauseEntered = AsyncGate()
            let pauseRelease = AsyncGate()
            let proxy = LocalEgressProxy(
                hostID: "host-handshakeeof-\(useSOCKS5 ? "socks5" : "http")",
                port: 0,
                username: "ctrlx",
                password: password
            )
            await proxy.setTestPauseHook { point in
                if case .afterHandshakeReply(1) = point {
                    await pauseEntered.open()
                    await pauseRelease.wait()
                }
            }
            let port = try await proxy.start()
            defer {
                Task {
                    await pauseRelease.open()
                    await proxy.stop()
                }
            }

            _ = await proxy.attachRemoteSession(epoch: epoch, authorized: true) { msg, msgEpoch in
                if case let .open(streamID, _, _, _) = msg.operation {
                    Task {
                        await proxy.enqueueRemoteInbound(
                            epoch: msgEpoch,
                            message: EgressTunnelMessage(.openAck(
                                streamID: streamID,
                                accepted: true,
                                initialWindowBytes: EgressLimits.defaultStreamWindowBytes,
                                rejectReason: nil
                            ))
                        )
                    }
                }
                return true
            }

            // Connect and send handshake request, deliberately delaying reading the response/body
            // so the local client acts as a slow receiver during graceful EOF drain.
            let conn = try await connectLocal(port: port, queue: testQueue)
            defer { conn.cancel() }
            var leftover = Data()
            if useSOCKS5 {
                try await socks5AuthPrefix(conn: conn, username: "ctrlx", password: password, buf: &leftover)
                let hostBytes = Array("api.openai.com".utf8)
                var req = Data([0x05, 0x01, 0x00, 0x03, UInt8(hostBytes.count)])
                req.append(contentsOf: hostBytes)
                req.append(UInt8((443 >> 8) & 0xFF))
                req.append(UInt8(443 & 0xFF))
                try await EgressConnectionIO.sendAll(req, on: conn)
            } else {
                let encoded = Data("ctrlx:\(password)".utf8).base64EncodedString()
                let req = "CONNECT api.openai.com:443 HTTP/1.1\r\nHost: api.openai.com:443\r\nProxy-Authorization: Basic \(encoded)\r\n\r\n"
                try await EgressConnectionIO.sendAll(Data(req.utf8), on: conn)
            }

            // Wait until handshake reply was written and `handleLocalClient` paused at `.afterHandshakeReply(1)`.
            try await pauseEntered.wait(timeout: .seconds(2))

            // Inject all 192 KiB of tail chunks + graceful `.close(.eof)` BEFORE `handleLocalClient` resumes!
            for chunk in chunks {
                await proxy.enqueueRemoteInbound(epoch: epoch, message: EgressTunnelMessage(.data(streamID: 1, payload: chunk)))
            }
            await proxy.enqueueRemoteInbound(epoch: epoch, message: EgressTunnelMessage(.close(streamID: 1, reason: .eof)))

            // Confirm `closeSingleStreamIfCurrent` moved stream 1 from `activeStreams` into `drainingStreams`.
            for _ in 0..<100 {
                let d = await proxy.diagnostics()
                if d.activeStreams == 0, d.drainingStreams == 1 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
            let pausedDiag = await proxy.diagnostics()
            #expect(pausedDiag.activeStreams == 0)
            #expect(pausedDiag.drainingStreams == 1)

            // Resume `handleLocalClient` (its post-reply guard sees `activeStreams[1] == nil` and returns):
            // it MUST NOT cancel `writeTask` or `connection` while graceful EOF drain is still running!
            await pauseRelease.open()
            try? await Task.sleep(for: .milliseconds(50))
            #expect(await proxy.diagnostics().drainingStreams == 1)

            // Now slow consumer begins reading handshake reply + full 3 MiB tail + clean TCP FIN!
            if useSOCKS5 {
                let reply = try await EgressConnectionIO.readExact(count: 10, from: conn, buffer: &leftover)
                #expect(reply[1] == 0x00)
            } else {
                let header = try await EgressConnectionIO.readHTTPHeaderBlock(from: conn, buffer: &leftover, maxBytes: 8_192)
                let firstLine = String(decoding: header, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
                #expect(firstLine.contains("200"))
            }

            var received = leftover
            var sawEOF = false
            while !sawEOF {
                let read = try await EgressConnectionIO.receiveChunk(from: conn, minLength: 1, maxLength: 32_768)
                if !read.data.isEmpty {
                    received.append(read.data)
                }
                if read.isEOF {
                    sawEOF = true
                }
            }
            #expect(sawEOF == true)
            #expect(received.count == expectedPayload.count)
            #expect(SHA256.hash(data: received) == expectedHash)

            for _ in 0..<100 {
                let d = await proxy.diagnostics()
                if d.activeStreams == 0, d.drainingStreams == 0 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            let finalDiag = await proxy.diagnostics()
            #expect(finalDiag.activeStreams == 0)
            #expect(finalDiag.drainingStreams == 0)

            conn.cancel()
            await proxy.stop()
        }
    }

    @Test("Review #5 (cross-epoch): Stale epoch handshake resuming after reconnect does not delete new epoch preActiveStreams or flow record for reused streamID 1")
    func crossEpochPreActiveHandshakeDoesNotCorruptNewEpochFirstChunksOrFlow() async throws {
        let password = "cross-epoch-preactive-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.crossepochpreactive")

        let chunk1 = Data(repeating: 0xA1, count: 8 * 1_024)
        let chunk2 = Data(repeating: 0xB2, count: 12 * 1_024)
        let chunk3 = Data(repeating: 0xC3, count: 10 * 1_024)
        var expectedPayload = Data()
        expectedPayload.append(chunk1)
        expectedPayload.append(chunk2)
        expectedPayload.append(chunk3)
        let expectedHash = SHA256.hash(data: expectedPayload)
        let upstreamProbe = Data("epoch2-upstream-after-stale-epoch1-cleanup".utf8)

        for useSOCKS5 in [false, true] {
            let epoch1 = UUID()
            let epoch2 = UUID()
            let epoch1Paused = AsyncGate()
            let epoch1Release = AsyncGate()
            let epoch2Paused = AsyncGate()
            let epoch2Release = AsyncGate()
            let epoch2OpenedStream1 = AsyncGate()
            let epoch2UpstreamReceived = AsyncGate()
            let epoch2ClosedStream1 = AsyncGate()
            let epoch2UnexpectedCloseCount = CounterBox()
            let pauseCalls = CounterBox()
            let epoch2UpstreamBox = CapturedDataBox()

            let proxy = LocalEgressProxy(
                hostID: "host-crossepoch-preactive-\(useSOCKS5 ? "socks5" : "http")",
                port: 0,
                username: "ctrlx",
                password: password
            )
            await proxy.setTestPauseHook { point in
                guard case .beforeActivateStream(1) = point else { return }
                let callIndex = pauseCalls.incrementAndGet()
                if callIndex == 1 {
                    await epoch1Paused.open()
                    await epoch1Release.wait()
                } else if callIndex == 2 {
                    await epoch2Paused.open()
                    await epoch2Release.wait()
                }
            }
            let port = try await proxy.start()
            defer {
                Task {
                    await epoch1Release.open()
                    await epoch2Release.open()
                    await proxy.stop()
                }
            }

            // Step 1: Attach epoch1, start client 1, receive openAck(1), and pause at `.beforeActivateStream(1)`.
            _ = await proxy.attachRemoteSession(epoch: epoch1, authorized: true) { msg, msgEpoch in
                if case let .open(streamID, _, _, _) = msg.operation {
                    Task {
                        await proxy.enqueueRemoteInbound(
                            epoch: msgEpoch,
                            message: EgressTunnelMessage(.openAck(
                                streamID: streamID,
                                accepted: true,
                                initialWindowBytes: EgressLimits.defaultStreamWindowBytes,
                                rejectReason: nil
                            ))
                        )
                    }
                }
                return true
            }

            let conn1 = try await connectLocal(port: port, queue: testQueue)
            defer { conn1.cancel() }
            var leftover1 = Data()
            if useSOCKS5 {
                try await socks5AuthPrefix(conn: conn1, username: "ctrlx", password: password, buf: &leftover1)
                let hostBytes = Array("api.openai.com".utf8)
                var req = Data([0x05, 0x01, 0x00, 0x03, UInt8(hostBytes.count)])
                req.append(contentsOf: hostBytes)
                req.append(UInt8((443 >> 8) & 0xFF))
                req.append(UInt8(443 & 0xFF))
                try await EgressConnectionIO.sendAll(req, on: conn1)
            } else {
                let encoded = Data("ctrlx:\(password)".utf8).base64EncodedString()
                let req = "CONNECT api.openai.com:443 HTTP/1.1\r\nHost: api.openai.com:443\r\nProxy-Authorization: Basic \(encoded)\r\n\r\n"
                try await EgressConnectionIO.sendAll(Data(req.utf8), on: conn1)
            }

            try await epoch1Paused.wait(timeout: .seconds(2))

            // Step 2: Rotate to epoch2 (`EgressStreamIDSequence` resets to streamID 1) and connect client 2.
            let allowEpoch2Close = ToggleBox(false)
            _ = await proxy.attachRemoteSession(epoch: epoch2, authorized: true) { msg, msgEpoch in
                guard msgEpoch == epoch2 else { return false }
                switch msg.operation {
                case let .open(streamID, _, _, _):
                    if streamID == 1 {
                        Task {
                            await epoch2OpenedStream1.open()
                            await proxy.enqueueRemoteInbound(
                                epoch: epoch2,
                                message: EgressTunnelMessage(.openAck(
                                    streamID: streamID,
                                    accepted: true,
                                    initialWindowBytes: EgressLimits.defaultStreamWindowBytes,
                                    rejectReason: nil
                                ))
                            )
                            try? await epoch2Paused.wait(timeout: .seconds(2))
                            await proxy.enqueueRemoteInbound(epoch: epoch2, message: EgressTunnelMessage(.data(streamID: streamID, payload: chunk1)))
                            await proxy.enqueueRemoteInbound(epoch: epoch2, message: EgressTunnelMessage(.data(streamID: streamID, payload: chunk2)))
                            await proxy.enqueueRemoteInbound(epoch: epoch2, message: EgressTunnelMessage(.data(streamID: streamID, payload: chunk3)))
                        }
                    }
                case let .data(streamID, payload) where streamID == 1:
                    epoch2UpstreamBox.append(payload)
                    if epoch2UpstreamBox.snapshot().count >= upstreamProbe.count {
                        Task { await epoch2UpstreamReceived.open() }
                    }
                case let .close(streamID, _) where streamID == 1:
                    if !allowEpoch2Close.get() {
                        epoch2UnexpectedCloseCount.increment()
                    }
                    Task { await epoch2ClosedStream1.open() }
                default:
                    break
                }
                return true
            }

            let conn2 = try await connectLocal(port: port, queue: testQueue)
            defer { conn2.cancel() }
            var leftover2 = Data()
            if useSOCKS5 {
                try await socks5AuthPrefix(conn: conn2, username: "ctrlx", password: password, buf: &leftover2)
                let hostBytes = Array("api.openai.com".utf8)
                var req = Data([0x05, 0x01, 0x00, 0x03, UInt8(hostBytes.count)])
                req.append(contentsOf: hostBytes)
                req.append(UInt8((443 >> 8) & 0xFF))
                req.append(UInt8(443 & 0xFF))
                try await EgressConnectionIO.sendAll(req, on: conn2)
            } else {
                let encoded = Data("ctrlx:\(password)".utf8).base64EncodedString()
                let req = "CONNECT api.openai.com:443 HTTP/1.1\r\nHost: api.openai.com:443\r\nProxy-Authorization: Basic \(encoded)\r\n\r\n"
                try await EgressConnectionIO.sendAll(Data(req.utf8), on: conn2)
            }

            try await epoch2OpenedStream1.wait(timeout: .seconds(2))
            try await epoch2Paused.wait(timeout: .seconds(2))
            // Allow epoch2 inbound consumer loop to stage all 3 first chunks in `preActiveStreams[1]`.
            try? await Task.sleep(for: .milliseconds(30))

            // Step 3: Resume stale epoch1 FIRST while epoch2 stays paused at `.beforeActivateStream(1)`.
            // Stale epoch1 MUST fail with 503/0x04 WITHOUT deleting epoch2's `preActiveStreams[1]` or `flow` stream 1!
            await epoch1Release.open()
            if useSOCKS5 {
                let reply1 = try await EgressConnectionIO.readExact(count: 10, from: conn1, buffer: &leftover1)
                #expect(reply1[1] == 0x04)
            } else {
                let header1 = try await EgressConnectionIO.readHTTPHeaderBlock(from: conn1, buffer: &leftover1, maxBytes: 8_192)
                let firstLine1 = String(decoding: header1, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
                #expect(firstLine1.contains("503"))
            }
            conn1.cancel()
            #expect(epoch2UnexpectedCloseCount.value == 0)

            // Step 4: Now resume epoch2 -> MUST succeed with 200/0x00, deliver all 3 buffered first chunks,
            // AND still hold a valid `flow` stream 1 capable of sending upstream bytes!
            await epoch2Release.open()
            if useSOCKS5 {
                let reply2 = try await EgressConnectionIO.readExact(count: 10, from: conn2, buffer: &leftover2)
                #expect(reply2[1] == 0x00)
            } else {
                let header2 = try await EgressConnectionIO.readHTTPHeaderBlock(from: conn2, buffer: &leftover2, maxBytes: 8_192)
                let firstLine2 = String(decoding: header2, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
                #expect(firstLine2.contains("200"))
            }

            let received2 = try await EgressConnectionIO.readExact(
                count: expectedPayload.count,
                from: conn2,
                buffer: &leftover2,
                maxChunk: 32_768
            )
            #expect(received2.count == expectedPayload.count)
            #expect(SHA256.hash(data: received2) == expectedHash)
            #expect(await proxy.diagnostics().activeStreams == 1)
            #expect(epoch2UnexpectedCloseCount.value == 0)

            try await EgressConnectionIO.sendAll(upstreamProbe, on: conn2)
            try await epoch2UpstreamReceived.wait(timeout: .seconds(2))
            #expect(epoch2UpstreamBox.snapshot() == upstreamProbe)

            // Normal close of client 2 sends `.close(1)` on epoch2 and zeroes local state.
            allowEpoch2Close.set(true)
            conn2.cancel()
            try await epoch2ClosedStream1.wait(timeout: .seconds(2))
            for _ in 0..<100 where await proxy.diagnostics().activeStreams > 0 {
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(await proxy.diagnostics().activeStreams == 0)
            await proxy.stop()
        }
    }

    @Test("Review #5 (cross-epoch drain sibling): Stale epoch sendAll catch does not abort new epoch draining stream reusing streamID 1")
    func crossEpochFailedHandshakeReplyDoesNotAbortNewEpochDrainingStream() async throws {
        let password = "cross-epoch-drain-secret"
        let testQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.crossepochdrain")

        let chunkCount = 96
        let chunkSize = 32 * 1_024
        var chunks: [Data] = []
        var expectedPayload = Data()
        for i in 0..<chunkCount {
            let chunk = Data(repeating: UInt8(0x41 + (i % 26)), count: chunkSize)
            chunks.append(chunk)
            expectedPayload.append(chunk)
        }
        let expectedHash = SHA256.hash(data: expectedPayload)

        let epoch1 = UUID()
        let epoch2 = UUID()
        let epoch1BeforeReplyPaused = AsyncGate()
        let epoch1BeforeReplyRelease = AsyncGate()
        let epoch2AfterReplyReached = AsyncGate()
        let beforeReplyCalls = CounterBox()

        let proxy = LocalEgressProxy(
            hostID: "host-crossepoch-drain",
            port: 0,
            username: "ctrlx",
            password: password
        )
        await proxy.setTestPauseHook { point in
            switch point {
            case .beforeHandshakeReply(1):
                if beforeReplyCalls.incrementAndGet() == 1 {
                    await epoch1BeforeReplyPaused.open()
                    await epoch1BeforeReplyRelease.wait()
                }
            case .afterHandshakeReply(1):
                await epoch2AfterReplyReached.open()
            default:
                break
            }
        }
        let port = try await proxy.start()
        defer {
            Task {
                await epoch1BeforeReplyRelease.open()
                await proxy.stop()
            }
        }

        // Step 1: Epoch1 registers activeStreams[1] and pauses right BEFORE `sendAll("HTTP/1.1 200 ...")`.
        _ = await proxy.attachRemoteSession(epoch: epoch1, authorized: true) { msg, msgEpoch in
            if case let .open(streamID, _, _, _) = msg.operation {
                Task {
                    await proxy.enqueueRemoteInbound(
                        epoch: msgEpoch,
                        message: EgressTunnelMessage(.openAck(
                            streamID: streamID,
                            accepted: true,
                            initialWindowBytes: EgressLimits.defaultStreamWindowBytes,
                            rejectReason: nil
                        ))
                    )
                }
            }
            return true
        }

        let conn1 = try await connectLocal(port: port, queue: testQueue)
        defer { conn1.cancel() }
        let encoded = Data("ctrlx:\(password)".utf8).base64EncodedString()
        let req = "CONNECT api.openai.com:443 HTTP/1.1\r\nHost: api.openai.com:443\r\nProxy-Authorization: Basic \(encoded)\r\n\r\n"
        try await EgressConnectionIO.sendAll(Data(req.utf8), on: conn1)
        try await epoch1BeforeReplyPaused.wait(timeout: .seconds(2))

        // Step 2: Rotate to epoch2 (`teardownRemoteWork` cancels conn1) and open slow-reading client 2 on reused streamID 1.
        _ = await proxy.attachRemoteSession(epoch: epoch2, authorized: true) { msg, msgEpoch in
            if case let .open(streamID, _, _, _) = msg.operation, msgEpoch == epoch2 {
                Task {
                    await proxy.enqueueRemoteInbound(
                        epoch: epoch2,
                        message: EgressTunnelMessage(.openAck(
                            streamID: streamID,
                            accepted: true,
                            initialWindowBytes: EgressLimits.defaultStreamWindowBytes,
                            rejectReason: nil
                        ))
                    )
                }
            }
            return true
        }

        let conn2 = try await connectLocal(port: port, queue: testQueue)
        defer { conn2.cancel() }
        try await EgressConnectionIO.sendAll(Data(req.utf8), on: conn2)
        try await epoch2AfterReplyReached.wait(timeout: .seconds(2))

        // Step 3: Push 3 MiB + graceful `.close(.eof)` on epoch2 stream 1 while slow client 2 has not read yet,
        // moving epoch2 stream 1 into `drainingStreams` (`activeStreams == 0`, `drainingStreams == 1`).
        for chunk in chunks {
            await proxy.enqueueRemoteInbound(epoch: epoch2, message: EgressTunnelMessage(.data(streamID: 1, payload: chunk)))
        }
        await proxy.enqueueRemoteInbound(epoch: epoch2, message: EgressTunnelMessage(.close(streamID: 1, reason: .eof)))

        for _ in 0..<100 {
            let d = await proxy.diagnostics()
            if d.activeStreams == 0, d.drainingStreams == 1 {
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let beforeStaleResume = await proxy.diagnostics()
        #expect(beforeStaleResume.activeStreams == 0)
        #expect(beforeStaleResume.drainingStreams == 1)

        // Step 4: Resume stale epoch1 -> `sendAll(200)` fails on cancelled conn1, enters `catch`, and calls
        // `abortDrainingStream(for: 1, epoch: epoch1)`. It MUST NOT abort epoch2's draining stream 1!
        await epoch1BeforeReplyRelease.open()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await proxy.diagnostics().drainingStreams == 1)

        // Step 5: Slow client 2 drains HTTP 200 + all 3 MiB + clean TCP FIN with intact SHA-256!
        var leftover2 = Data()
        let header2 = try await EgressConnectionIO.readHTTPHeaderBlock(from: conn2, buffer: &leftover2, maxBytes: 8_192)
        let firstLine2 = String(decoding: header2, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
        #expect(firstLine2.contains("200"))

        var received2 = leftover2
        var sawEOF = false
        while !sawEOF {
            let read = try await EgressConnectionIO.receiveChunk(from: conn2, minLength: 1, maxLength: 32_768)
            if !read.data.isEmpty {
                received2.append(read.data)
            }
            if read.isEOF {
                sawEOF = true
            }
        }
        #expect(sawEOF == true)
        #expect(received2.count == expectedPayload.count)
        #expect(SHA256.hash(data: received2) == expectedHash)

        for _ in 0..<100 {
            let d = await proxy.diagnostics()
            if d.activeStreams == 0, d.drainingStreams == 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let finalDiag = await proxy.diagnostics()
        #expect(finalDiag.activeStreams == 0)
        #expect(finalDiag.drainingStreams == 0)
        conn2.cancel()
        await proxy.stop()
    }
}

private func openRawLoopbackConnectSocket(port: UInt16, target: String, auth: String) throws -> Int32 {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
        throw EgressConnectionError.failed("socket() failed with errno \(errno)")
    }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let connectResult = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connectResult == 0 else {
        let err = errno
        _ = Darwin.close(fd)
        throw EgressConnectionError.failed("connect() failed with errno \(err)")
    }
    let encoded = Data(auth.utf8).base64EncodedString()
    let req = Data("CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\nProxy-Authorization: Basic \(encoded)\r\n\r\n".utf8)
    let sent = req.withUnsafeBytes { raw in
        Darwin.send(fd, raw.baseAddress, raw.count, 0)
    }
    guard sent == req.count else {
        let err = errno
        _ = Darwin.close(fd)
        throw EgressConnectionError.failed("send() failed with errno \(err)")
    }
    return fd
}

// MARK: - Test Helpers

private func rejectReason<T>(of result: Result<T, EgressRejectReason>) -> EgressRejectReason? {
    if case let .failure(reason) = result {
        return reason
    }
    return nil
}

final private class ToggleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(_ value: Bool) {
        self.value = value
    }

    func get() -> Bool {
        lock.withLock { value }
    }

    func set(_ newValue: Bool) {
        lock.withLock { value = newValue }
    }
}

final private class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.withLock { count }
    }

    func increment() {
        lock.withLock { count += 1 }
    }

    func incrementAndGet() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

final private class CapturedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.withLock { data.append(chunk) }
    }

    func snapshot() -> Data {
        lock.withLock { data }
    }
}

final private class InstantBox: @unchecked Sendable {
    private let lock = NSLock()
    private var instant: ContinuousClock.Instant?

    func recordNow() {
        let now = ContinuousClock.now
        lock.withLock {
            if instant == nil {
                instant = now
            }
        }
    }

    func clear() {
        lock.withLock { instant = nil }
    }

    func get() -> ContinuousClock.Instant? {
        lock.withLock { instant }
    }
}

final private class GateRefBox: @unchecked Sendable {
    private let lock = NSLock()
    private var gate: AsyncGate

    init(_ gate: AsyncGate) {
        self.gate = gate
    }

    func get() -> AsyncGate {
        lock.withLock { gate }
    }

    func set(_ newGate: AsyncGate) {
        lock.withLock { gate = newGate }
    }
}

final private class DrainStreamBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stream: SlowDrainSinkStream?

    func set(_ newStream: SlowDrainSinkStream) {
        lock.withLock { stream = newStream }
    }

    func get() -> SlowDrainSinkStream? {
        lock.withLock { stream }
    }
}

private actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isOpen: Bool {
        opened
    }

    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { cont in
            if opened {
                cont.resume()
            } else {
                waiters.append(cont)
            }
        }
    }

    func wait(timeout: Duration) async throws {
        guard !opened else { return }
        let deadline = ContinuousClock.now + timeout
        while !opened, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        if !opened {
            throw EgressConnectionError.timedOut
        }
    }

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for cont in pending {
            cont.resume()
        }
    }
}

final private class MessageCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [EgressTunnelMessage] = []

    func append(_ message: EgressTunnelMessage) {
        lock.withLock { messages.append(message) }
    }

    func snapshot() -> [EgressTunnelMessage] {
        lock.withLock { messages }
    }

    func waitForOpenAck(streamID: UInt32) async -> (accepted: Bool, rejectReason: EgressRejectReason?)? {
        for _ in 0..<80 {
            let current = snapshot()
            for msg in current {
                if case let .openAck(id, accepted, _, reason) = msg.operation, id == streamID {
                    return (accepted, reason)
                }
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }
}

private actor MockEchoStream: EgressOutboundStream {
    private(set) var wasClosed = false
    private var incoming: [Data] = []
    private var waiter: CheckedContinuation<EgressReadResult, Error>?

    func read(maxBytes: Int) async throws -> EgressReadResult {
        if wasClosed {
            return EgressReadResult(data: Data(), isEOF: true)
        }
        if !incoming.isEmpty {
            let first = incoming.removeFirst()
            return EgressReadResult(data: first, isEOF: false)
        }
        return try await withCheckedThrowingContinuation { cont in
            if wasClosed {
                cont.resume(returning: EgressReadResult(data: Data(), isEOF: true))
            } else {
                waiter = cont
            }
        }
    }

    func write(_ data: Data) async throws {
        guard !wasClosed else { throw EgressConnectionError.cancelled }
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: EgressReadResult(data: data, isEOF: false))
        } else {
            incoming.append(data)
        }
    }

    func close() async {
        wasClosed = true
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: EgressReadResult(data: Data(), isEOF: true))
        }
    }
}

private actor SlowDrainSinkStream: EgressOutboundStream {
    private let pauseAfterBytes: Int
    private let closeEnteredGate: AsyncGate?
    private let closePauseGate: AsyncGate?
    private var paused = false
    private var released = false
    private var closed = false
    private var finishedWriting = false
    private var buffer = Data()
    private var pauseWaiter: CheckedContinuation<Void, Never>?
    private var readWaiter: CheckedContinuation<EgressReadResult, Error>?

    init(
        pauseAfterBytes: Int,
        closeEnteredGate: AsyncGate? = nil,
        closePauseGate: AsyncGate? = nil
    ) {
        self.pauseAfterBytes = pauseAfterBytes
        self.closeEnteredGate = closeEnteredGate
        self.closePauseGate = closePauseGate
    }

    var isPaused: Bool {
        paused
    }

    var wasClosed: Bool {
        closed
    }

    var didFinishWriting: Bool {
        finishedWriting
    }

    var receivedCount: Int {
        buffer.count
    }

    var receivedData: Data {
        buffer
    }

    func read(maxBytes: Int) async throws -> EgressReadResult {
        _ = maxBytes
        if closed {
            return EgressReadResult(data: Data(), isEOF: true)
        }
        return try await withCheckedThrowingContinuation { cont in
            if closed {
                cont.resume(returning: EgressReadResult(data: Data(), isEOF: true))
            } else {
                readWaiter = cont
            }
        }
    }

    func write(_ data: Data) async throws {
        guard !closed else { throw EgressConnectionError.cancelled }
        buffer.append(data)
        if !released, buffer.count >= pauseAfterBytes {
            paused = true
            await withCheckedContinuation { cont in
                if released || closed {
                    cont.resume()
                } else {
                    pauseWaiter = cont
                }
            }
        }
    }

    func resumeDrain() {
        released = true
        paused = false
        if let waiter = pauseWaiter {
            pauseWaiter = nil
            waiter.resume()
        }
    }

    func finishWriting() async {
        finishedWriting = true
    }

    func close() async {
        if let closeEnteredGate {
            await closeEnteredGate.open()
        }
        if let closePauseGate {
            await closePauseGate.wait()
        }
        closed = true
        if let waiter = pauseWaiter {
            pauseWaiter = nil
            waiter.resume()
        }
        if let waiter = readWaiter {
            readWaiter = nil
            waiter.resume(returning: EgressReadResult(data: Data(), isEOF: true))
        }
    }
}

private actor LoopbackEchoServer {
    let port: UInt16
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.gravtice.ctrlx.egress.echoserver")
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    private init(port: UInt16, listener: NWListener) {
        self.port = port
        self.listener = listener
    }

    static func start() async throws -> LoopbackEchoServer {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "com.gravtice.ctrlx.egress.echoserver.start")

        final class ServerHolder: @unchecked Sendable {
            private let lock = NSLock()
            weak var server: LoopbackEchoServer?
            var pending: [NWConnection] = []
            func accept(_ conn: NWConnection) {
                let target: LoopbackEchoServer? = lock.withLock {
                    if let server {
                        return server
                    }
                    pending.append(conn)
                    return nil
                }
                if let target {
                    Task { await target.serve(conn) }
                }
            }

            func bind(_ server: LoopbackEchoServer) {
                let buffered: [NWConnection] = lock.withLock {
                    self.server = server
                    let copy = pending
                    pending.removeAll()
                    return copy
                }
                for conn in buffered {
                    Task { await server.serve(conn) }
                }
            }
        }

        let holder = ServerHolder()
        listener.newConnectionHandler = { conn in
            holder.accept(conn)
        }

        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            let done = EgressOneShotFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard done.trySet() else { return }
                    cont.resume(returning: listener.port?.rawValue ?? 0)
                case let .failed(error):
                    guard done.trySet() else { return }
                    cont.resume(throwing: error)
                case let .waiting(error):
                    guard done.trySet() else { return }
                    cont.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        let server = LoopbackEchoServer(port: port, listener: listener)
        holder.bind(server)
        return server
    }

    private func serve(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        connections[id] = conn
        conn.start(queue: queue)
        Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let chunk = try await EgressConnectionIO.receiveChunk(from: conn, minLength: 1, maxLength: 32_768)
                    if !chunk.data.isEmpty {
                        try await EgressConnectionIO.sendAll(chunk.data, on: conn)
                    }
                    if chunk.isEOF {
                        break
                    }
                } catch {
                    break
                }
            }
            conn.cancel()
            await self?.remove(id)
        }
    }

    private func remove(_ id: ObjectIdentifier) {
        connections.removeValue(forKey: id)
    }

    func stop() {
        listener.cancel()
        for conn in connections.values {
            conn.cancel()
        }
        connections.removeAll()
    }
}

/// Real loopback TCP sink server that never writes back (keeping peer `receiveChunk` parked)
/// and holds reads behind an explicit pause gate to reproduce real socket backpressure on EOF.
private actor LoopbackPausableSinkServer {
    struct FinishedResult: Sendable {
        let data: Data
        let sawEOF: Bool
    }

    let port: UInt16
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.gravtice.ctrlx.egress.pausablesink")
    private var connections: [NWConnection] = []
    private var finished: [Int: FinishedResult] = [:]
    private var consuming = false
    private var consumeWaiters: [CheckedContinuation<Void, Never>] = []

    private init(port: UInt16, listener: NWListener) {
        self.port = port
        self.listener = listener
    }

    static func start() async throws -> LoopbackPausableSinkServer {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "com.gravtice.ctrlx.egress.pausablesink.start")

        final class Holder: @unchecked Sendable {
            private let lock = NSLock()
            weak var server: LoopbackPausableSinkServer?
            var pending: [NWConnection] = []
            func accept(_ conn: NWConnection) {
                let target: LoopbackPausableSinkServer? = lock.withLock {
                    if let server {
                        return server
                    }
                    pending.append(conn)
                    return nil
                }
                if let target {
                    Task { await target.handle(conn) }
                }
            }

            func bind(_ server: LoopbackPausableSinkServer) {
                let buffered: [NWConnection] = lock.withLock {
                    self.server = server
                    let copy = pending
                    pending.removeAll()
                    return copy
                }
                for conn in buffered {
                    Task { await server.handle(conn) }
                }
            }
        }

        let holder = Holder()
        listener.newConnectionHandler = { conn in
            holder.accept(conn)
        }

        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            let done = EgressOneShotFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard done.trySet() else { return }
                    cont.resume(returning: listener.port?.rawValue ?? 0)
                case let .failed(error):
                    guard done.trySet() else { return }
                    cont.resume(throwing: error)
                case let .waiting(error):
                    guard done.trySet() else { return }
                    cont.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        let server = LoopbackPausableSinkServer(port: port, listener: listener)
        holder.bind(server)
        return server
    }

    func pauseConsuming() {
        consuming = false
    }

    func resumeConsuming() {
        consuming = true
        let waiters = consumeWaiters
        consumeWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func waitUntilConsuming() async {
        guard !consuming else { return }
        await withCheckedContinuation { cont in
            if consuming {
                cont.resume()
            } else {
                consumeWaiters.append(cont)
            }
        }
    }

    func waitForAcceptedCount(_ target: Int) async {
        for _ in 0..<200 where connections.count < target {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func waitForFinishedConnection(index: Int, timeout: Duration) async throws -> FinishedResult {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let result = finished[index] {
                return result
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        if let result = finished[index] {
            return result
        }
        throw EgressConnectionError.timedOut
    }

    private func handle(_ conn: NWConnection) {
        let index = connections.count
        connections.append(conn)
        conn.start(queue: queue)
        Task { [weak self] in
            guard let self else { return }
            await self.waitUntilConsuming()
            var received = Data()
            var sawEOF = false
            while !Task.isCancelled {
                do {
                    let chunk = try await EgressConnectionIO.receiveChunk(from: conn, minLength: 1, maxLength: 32_768)
                    if !chunk.data.isEmpty {
                        received.append(chunk.data)
                    }
                    if chunk.isEOF {
                        sawEOF = true
                        break
                    }
                } catch {
                    break
                }
            }
            conn.cancel()
            await self.recordFinished(index: index, result: FinishedResult(data: received, sawEOF: sawEOF))
        }
    }

    private func recordFinished(index: Int, result: FinishedResult) {
        finished[index] = result
    }

    func stop() {
        resumeConsuming()
        listener.cancel()
        for conn in connections {
            conn.cancel()
        }
        connections.removeAll()
    }
}

private func connectLocal(port: UInt16, queue: DispatchQueue) async throws -> NWConnection {
    let conn = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    try await EgressConnectionIO.start(conn, queue: queue, timeoutSeconds: 5)
    return conn
}

private func rawHTTPConnect(port: UInt16, target: String, auth: String?, queue: DispatchQueue) async throws -> (statusLine: String, remaining: Data) {
    let conn = try await connectLocal(port: port, queue: queue)
    defer { conn.cancel() }
    var req = "CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\n"
    if let auth {
        let encoded = Data(auth.utf8).base64EncodedString()
        req += "Proxy-Authorization: Basic \(encoded)\r\n"
    }
    req += "\r\n"
    try await EgressConnectionIO.sendAll(Data(req.utf8), on: conn)
    var buf = Data()
    let header = try await EgressConnectionIO.readHTTPHeaderBlock(from: conn, buffer: &buf, maxBytes: 8_192)
    let firstLine = String(bytes: header, encoding: .utf8)?.components(separatedBy: "\r\n").first ?? ""
    return (firstLine, buf)
}

private func rawPlainHTTPGet(port: UInt16, queue: DispatchQueue) async throws -> String {
    let conn = try await connectLocal(port: port, queue: queue)
    defer { conn.cancel() }
    let req = "GET http://www.gstatic.com/generate_204 HTTP/1.1\r\nHost: www.gstatic.com\r\n\r\n"
    try await EgressConnectionIO.sendAll(Data(req.utf8), on: conn)
    var buf = Data()
    let header = try await EgressConnectionIO.readHTTPHeaderBlock(from: conn, buffer: &buf, maxBytes: 8_192)
    return String(bytes: header, encoding: .utf8)?.components(separatedBy: "\r\n").first ?? ""
}

private func openAuthenticatedHTTPConnectSocket(port: UInt16, target: String, auth: String, queue: DispatchQueue) async throws -> NWConnection {
    let conn = try await connectLocal(port: port, queue: queue)
    let encoded = Data(auth.utf8).base64EncodedString()
    let req = "CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\nProxy-Authorization: Basic \(encoded)\r\n\r\n"
    try await EgressConnectionIO.sendAll(Data(req.utf8), on: conn)
    var buf = Data()
    let header = try await EgressConnectionIO.readHTTPHeaderBlock(from: conn, buffer: &buf, maxBytes: 8_192)
    let firstLine = String(bytes: header, encoding: .utf8)?.components(separatedBy: "\r\n").first ?? ""
    guard firstLine.contains("200") else {
        conn.cancel()
        throw EgressConnectionError.failed("Unexpected CONNECT status: \(firstLine)")
    }
    return conn
}

private func httpConnectEcho(port: UInt16, target: String, auth: String, payload: Data, queue: DispatchQueue) async throws -> Data {
    let conn = try await openAuthenticatedHTTPConnectSocket(port: port, target: target, auth: auth, queue: queue)
    defer { conn.cancel() }
    return try await echoPayload(payload, over: conn)
}

private func rawSOCKS5NoAuth(port: UInt16, queue: DispatchQueue) async throws -> Data {
    let conn = try await connectLocal(port: port, queue: queue)
    defer { conn.cancel() }
    try await EgressConnectionIO.sendAll(Data([0x05, 0x01, 0x00]), on: conn)
    var buf = Data()
    return try await EgressConnectionIO.readExact(count: 2, from: conn, buffer: &buf)
}

private func socks5AuthPrefix(conn: NWConnection, username: String, password: String, buf: inout Data) async throws {
    try await EgressConnectionIO.sendAll(Data([0x05, 0x01, 0x02]), on: conn)
    let method = try await EgressConnectionIO.readExact(count: 2, from: conn, buffer: &buf)
    guard method == Data([0x05, 0x02]) else { throw EgressConnectionError.failed("SOCKS5 method mismatch") }
    var auth = Data([0x01, UInt8(username.utf8.count)])
    auth.append(contentsOf: username.utf8)
    auth.append(UInt8(password.utf8.count))
    auth.append(contentsOf: password.utf8)
    try await EgressConnectionIO.sendAll(auth, on: conn)
    let authReply = try await EgressConnectionIO.readExact(count: 2, from: conn, buffer: &buf)
    guard authReply == Data([0x01, 0x00]) else { throw EgressConnectionError.failed("SOCKS5 auth rejected") }
}

private func rawSOCKS5Connect(port: UInt16, host: String, targetPort: UInt16, username: String, password: String, queue: DispatchQueue) async throws -> (replyCode: UInt8, connection: NWConnection) {
    let conn = try await connectLocal(port: port, queue: queue)
    var buf = Data()
    try await socks5AuthPrefix(conn: conn, username: username, password: password, buf: &buf)
    let hostBytes = Array(host.utf8)
    var req = Data([0x05, 0x01, 0x00, 0x03, UInt8(hostBytes.count)])
    req.append(contentsOf: hostBytes)
    req.append(UInt8((targetPort >> 8) & 0xFF))
    req.append(UInt8(targetPort & 0xFF))
    try await EgressConnectionIO.sendAll(req, on: conn)
    let reply = try await EgressConnectionIO.readExact(count: 10, from: conn, buffer: &buf)
    if reply[1] != 0x00 {
        conn.cancel()
    }
    return (reply[1], conn)
}

private func rawSOCKS5CustomRequest(port: UInt16, username: String, password: String, cmd: UInt8, atyp: UInt8, host: String, targetPort: UInt16, queue: DispatchQueue) async throws -> UInt8 {
    let conn = try await connectLocal(port: port, queue: queue)
    defer { conn.cancel() }
    var buf = Data()
    try await socks5AuthPrefix(conn: conn, username: username, password: password, buf: &buf)
    let hostBytes = Array(host.utf8)
    var req = Data([0x05, cmd, 0x00, atyp, UInt8(hostBytes.count)])
    req.append(contentsOf: hostBytes)
    req.append(UInt8((targetPort >> 8) & 0xFF))
    req.append(UInt8(targetPort & 0xFF))
    try await EgressConnectionIO.sendAll(req, on: conn)
    let reply = try await EgressConnectionIO.readExact(count: 10, from: conn, buffer: &buf)
    return reply[1]
}

private func rawSOCKS5IPv4Request(port: UInt16, username: String, password: String, ipv4: [UInt8], targetPort: UInt16, queue: DispatchQueue) async throws -> UInt8 {
    let conn = try await connectLocal(port: port, queue: queue)
    defer { conn.cancel() }
    var buf = Data()
    try await socks5AuthPrefix(conn: conn, username: username, password: password, buf: &buf)
    var req = Data([0x05, 0x01, 0x00, 0x01])
    req.append(contentsOf: ipv4)
    req.append(UInt8((targetPort >> 8) & 0xFF))
    req.append(UInt8(targetPort & 0xFF))
    try await EgressConnectionIO.sendAll(req, on: conn)
    let reply = try await EgressConnectionIO.readExact(count: 10, from: conn, buffer: &buf)
    return reply[1]
}

private func socks5Echo(port: UInt16, host: String, targetPort: UInt16, username: String, password: String, payload: Data, queue: DispatchQueue) async throws -> Data {
    let (reply, conn) = try await rawSOCKS5Connect(port: port, host: host, targetPort: targetPort, username: username, password: password, queue: queue)
    defer { conn.cancel() }
    guard reply == 0x00 else {
        throw EgressConnectionError.failed("SOCKS5 CONNECT failed with code \(reply)")
    }
    return try await echoPayload(payload, over: conn)
}

private func echoPayload(_ payload: Data, over conn: NWConnection) async throws -> Data {
    async let writer: Void = {
        var offset = 0
        while offset < payload.count {
            let end = min(offset + 24_576, payload.count)
            try await EgressConnectionIO.sendAll(payload.subdata(in: offset..<end), on: conn)
            offset = end
        }
    }()

    var received = Data()
    received.reserveCapacity(payload.count)
    while received.count < payload.count {
        let chunk = try await EgressConnectionIO.receiveChunk(from: conn, minLength: 1, maxLength: 32_768)
        if !chunk.data.isEmpty {
            received.append(chunk.data)
        }
        if chunk.isEOF {
            break
        }
    }
    try await writer
    return received
}

final private class ProxyRouterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var proxy: LocalEgressProxy

    init(_ proxy: LocalEgressProxy) {
        self.proxy = proxy
    }

    func set(_ newProxy: LocalEgressProxy) {
        lock.withLock {
            proxy = newProxy
        }
    }

    func forward(epoch: UUID, message: EgressTunnelMessage) async {
        let target = lock.withLock { proxy }
        await target.enqueueRemoteInbound(epoch: epoch, message: message)
    }
}

/// Minimal in-process Vapor WebSocket bridge mirroring production `WebSocketController`:
/// blindly forwards `CXR2` binary chunks with per-chunk ACKs (zero payload inspection)
/// and legacy JSON frames between one Host and one Viewer.
private struct LoopbackRelayBridge {
    private enum BridgeError: Error {
        case noPort
    }

    final private class Hub: @unchecked Sendable {
        private let lock = NSLock()
        let advertiseTransportV2: Bool
        var hostSocket: Vapor.WebSocket?
        var viewerSocket: Vapor.WebSocket?
        var hostInfo: (publicKey: String, publicKeyId: String, deviceName: String, connectionID: UUID)?
        var viewerInfo: (publicKey: String, publicKeyId: String, deviceName: String, connectionID: UUID)?
        var forwardedTextCount = 0
        var onViewerDisconnectedSentToHost: (@Sendable () -> Void)?
        private let workContinuation: AsyncStream<@Sendable () async -> Void>.Continuation
        private let workerTask: Task<Void, Never>

        init(advertiseTransportV2: Bool) {
            self.advertiseTransportV2 = advertiseTransportV2
            let (stream, continuation) = AsyncStream<@Sendable () async -> Void>.makeStream()
            self.workContinuation = continuation
            self.workerTask = Task {
                for await action in stream {
                    await action()
                }
            }
        }

        private func enqueueSerial(_ action: @escaping @Sendable () async -> Void) {
            workContinuation.yield(action)
        }

        func shutdown() {
            workContinuation.finish()
            workerTask.cancel()
        }

        func handleFrame(_ data: Data, from socket: Vapor.WebSocket) {
            if RelayTransportFrame.recognizes(data) {
                guard let frame = try? RelayTransportFrame(decoding: data, maxChunkBytes: RelayTransportConfig.maximumChunkBytes) else {
                    return
                }
                let peer: Vapor.WebSocket? = lock.withLock {
                    if hostSocket === socket {
                        return viewerSocket
                    }
                    if viewerSocket === socket {
                        return hostSocket
                    }
                    return nil
                }
                if let peer {
                    enqueueSerial {
                        try? await peer.send(raw: data, opcode: .binary)
                        if let ack = try? frame.acknowledgement.encode() {
                            try? await socket.send(raw: ack, opcode: .binary)
                        }
                    }
                }
                return
            }

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let msg = try? decoder.decode(WebSocketMessage.self, from: data) else { return }
            let version: Int? = advertiseTransportV2 ? RelayTransportFrame.version : nil

            switch msg {
            case let .registerHost(reg):
                let (hostConnID, viewerInfoSnapshot): (UUID, (Vapor.WebSocket, (publicKey: String, publicKeyId: String, deviceName: String, connectionID: UUID))?) = lock.withLock {
                    let connID = (hostSocket === socket ? hostInfo?.connectionID : nil) ?? UUID()
                    hostSocket = socket
                    hostInfo = (reg.publicKey, reg.publicKeyId, reg.deviceName, connID)
                    if let vs = viewerSocket, let vi = viewerInfo {
                        return (connID, (vs, vi))
                    }
                    return (connID, nil)
                }
                enqueueSerial {
                    try? await Self.sendJSON(.hostRegistered(HostRegisteredMessage(success: true, relayTransportVersion: version)), to: socket)
                    if let (vs, vi) = viewerInfoSnapshot {
                        try? await Self.sendJSON(.viewerConnected(ViewerConnectedMessage(publicKey: vi.publicKey, publicKeyId: vi.publicKeyId, deviceName: vi.deviceName, connectionID: vi.connectionID)), to: socket)
                        try? await Self.sendJSON(.hostConnected(ViewerConnectedMessage(publicKey: reg.publicKey, publicKeyId: reg.publicKeyId, deviceName: reg.deviceName, connectionID: hostConnID)), to: vs)
                    }
                }

            case let .registerViewer(reg):
                let (viewerConnID, hostInfoSnapshot): (UUID, (Vapor.WebSocket, (publicKey: String, publicKeyId: String, deviceName: String, connectionID: UUID))?) = lock.withLock {
                    let connID = (viewerSocket === socket ? viewerInfo?.connectionID : nil) ?? UUID()
                    viewerSocket = socket
                    viewerInfo = (reg.publicKey, reg.publicKeyId, reg.deviceName, connID)
                    if let hs = hostSocket, let hi = hostInfo {
                        return (connID, (hs, hi))
                    }
                    return (connID, nil)
                }
                enqueueSerial {
                    try? await Self.sendJSON(.viewerRegistered(ViewerRegisteredMessage(success: true, relayTransportVersion: version)), to: socket)
                    if let (hs, hi) = hostInfoSnapshot {
                        try? await Self.sendJSON(.hostConnected(ViewerConnectedMessage(publicKey: hi.publicKey, publicKeyId: hi.publicKeyId, deviceName: hi.deviceName, connectionID: hi.connectionID)), to: socket)
                        try? await Self.sendJSON(.viewerConnected(ViewerConnectedMessage(publicKey: reg.publicKey, publicKeyId: reg.publicKeyId, deviceName: reg.deviceName, connectionID: viewerConnID)), to: hs)
                    }
                }

            case .ping:
                enqueueSerial { try? await Self.sendJSON(.pong, to: socket) }

            case .pong:
                break

            default:
                let peer: Vapor.WebSocket? = lock.withLock {
                    forwardedTextCount += 1
                    if hostSocket === socket {
                        return viewerSocket
                    }
                    if viewerSocket === socket {
                        return hostSocket
                    }
                    return nil
                }
                if let peer {
                    enqueueSerial { try? await peer.send(raw: data, opcode: .binary) }
                }
            }
        }

        func handleClose(_ socket: Vapor.WebSocket) {
            let (notifyViewer, notifyHost): (Vapor.WebSocket?, Vapor.WebSocket?) = lock.withLock {
                if hostSocket === socket {
                    hostSocket = nil
                    return (viewerSocket, nil)
                }
                if viewerSocket === socket {
                    viewerSocket = nil
                    return (nil, hostSocket)
                }
                return (nil, nil)
            }
            if let notifyViewer {
                enqueueSerial { try? await Self.sendJSON(.hostDisconnected, to: notifyViewer) }
            }
            if let notifyHost {
                let onSent = lock.withLock { onViewerDisconnectedSentToHost }
                enqueueSerial {
                    onSent?()
                    try? await Self.sendJSON(.viewerDisconnected, to: notifyHost)
                }
            }
        }

        func setOnViewerDisconnectedSentToHost(_ handler: (@Sendable () -> Void)?) {
            lock.withLock { onViewerDisconnectedSentToHost = handler }
        }

        private static func sendJSON(_ message: WebSocketMessage, to socket: Vapor.WebSocket) async throws {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(message)
            try await socket.send(raw: data, opcode: .text)
        }
    }

    let app: Application
    let port: Int
    private let hub: Hub

    var forwardedTextCount: Int {
        hub.forwardedTextCount
    }

    func setOnViewerDisconnectedSentToHost(_ handler: (@Sendable () -> Void)?) {
        hub.setOnViewerDisconnectedSentToHost(handler)
    }

    static func start(advertiseTransportV2: Bool) async throws -> Self {
        let app = try await Application.make(.testing)
        let hub = Hub(advertiseTransportV2: advertiseTransportV2)

        app.webSocket("api", "ws", maxFrameSize: .init(integerLiteral: RelayPayloadLimits.maxWebSocketFrameBytes)) { _, ws in
            ws.onBinary { ws, buffer in
                hub.handleFrame(Data(buffer.readableBytesView), from: ws)
            }
            ws.onText { ws, text in
                hub.handleFrame(Data(text.utf8), from: ws)
            }
            ws.onClose.whenComplete { _ in
                hub.handleClose(ws)
            }
        }

        do {
            try await app.asyncBoot()
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            guard let port = app.http.server.shared.localAddress?.port else {
                await app.server.shutdown()
                try await app.asyncShutdown()
                throw BridgeError.noPort
            }
            return Self(app: app, port: port, hub: hub)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    func stop() {
        hub.shutdown()
        let app = app
        Task {
            await app.server.shutdown()
            try? await app.asyncShutdown()
        }
    }
}

/// Ref-counted lease around `VersionCompatibility.appVersionOverride` so parallel WebSocket
/// tests in the same process never clobber each other's version override on `defer`.
@MainActor
private enum VersionOverrideLease {
    private static var activeCount = 0
    private static var savedPrevious: String?

    static func acquire(_ version: String) {
        if activeCount == 0 {
            savedPrevious = VersionCompatibility.appVersionOverride
        }
        activeCount += 1
        VersionCompatibility.appVersionOverride = version
    }

    static func release() {
        guard activeCount > 0 else { return }
        activeCount -= 1
        if activeCount == 0 {
            VersionCompatibility.appVersionOverride = savedPrevious
            savedPrevious = nil
        }
    }
}

/// Test `TerminalStreamSending` double that delays `.streamEnd` delivery by `streamEndDelay`
/// to prove `HostTerminalConnection.suspendTerminal()` resets `HostEgressGateway` concurrently (Review #13).
final private class SlowStopTerminalStreamSender: TerminalStreamSending, @unchecked Sendable {
    private let streamEndDelay: Duration
    private let lock = NSLock()
    private var finishedStop = false

    init(streamEndDelay: Duration) {
        self.streamEndDelay = streamEndDelay
    }

    var didFinishStop: Bool {
        lock.withLock { finishedStop }
    }

    func sendTerminalStream(
        _ streamMessage: TerminalStreamMessage,
        to viewerIds: Set<String>,
        leaseIDs: [String: UUID]
    ) async {
        _ = (viewerIds, leaseIDs)
        if case .streamEnd = streamMessage.updateType {
            try? await Task.sleep(for: streamEndDelay)
            lock.withLock { finishedStop = true }
        }
    }
}
