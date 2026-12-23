import CtrlxNetworking
import Foundation
import Logging
import Vapor

/// Routes messages between host and viewer devices
actor RelayService {
    private let pairingService: PairingService
    private let connectionHub: ConnectionHub
    private let pushQueue: APNsSendQueue?
    private let metricsService: MetricsService
    private let accessService: RelayAccessService?
    private let logger = Logger(label: "relay-service")

    init(
        pairingService: PairingService,
        connectionHub: ConnectionHub,
        pushQueue: APNsSendQueue?,
        metricsService: MetricsService,
        accessService: RelayAccessService? = nil
    ) {
        self.pairingService = pairingService
        self.connectionHub = connectionHub
        self.pushQueue = pushQueue
        self.metricsService = metricsService
        self.accessService = accessService
    }

    // MARK: - Connection Notifications

    func shutdown() async {
        await pushQueue?.shutdown()
    }

    /// Notify paired device of connection/disconnection
    func notifyConnection(pairId: String, deviceType: DeviceType, connected: Bool) async {
        let targetDevice: DeviceType = deviceType == .host ? .viewer : .host

        let message: WebSocketMessage
        switch (deviceType, connected) {
        case (.host, true):
            // Host connected - notify viewer with host's public key
            guard let hostKeyInfo = await pairingService.getHostPublicKey(pairId: pairId) else {
                logger.warning("Host connected but no public key available, skipping notification")
                return
            }
            let hostDeviceName = await pairingService.getHostDeviceName(pairId: pairId)
            let connectedMessage = ViewerConnectedMessage(
                publicKey: hostKeyInfo.key,
                publicKeyId: hostKeyInfo.keyId,
                deviceName: hostDeviceName,
                connectionID: await connectionHub.getConnection(pairId: pairId, deviceType: .host)?.id
            )
            message = .hostConnected(connectedMessage)
        case (.host, false):
            message = .hostDisconnected
        case (.viewer, true):
            // Viewer connected - notify host with viewer's public key
            guard let viewerKeyInfo = await pairingService.getViewerPublicKey(pairId: pairId) else {
                logger.warning("Viewer connected but no public key available, skipping notification")
                return
            }
            let viewerDeviceName = await pairingService.getViewerDeviceName(pairId: pairId)
            let connectedMessage = ViewerConnectedMessage(
                publicKey: viewerKeyInfo.key,
                publicKeyId: viewerKeyInfo.keyId,
                deviceName: viewerDeviceName,
                connectionID: await connectionHub.getConnection(pairId: pairId, deviceType: .viewer)?.id
            )
            message = .viewerConnected(connectedMessage)
        case (.viewer, false):
            message = .viewerDisconnected
        }

        await connectionHub.send(message, to: pairId, deviceType: targetDevice)
    }

    // MARK: - Message Handling

    /// Fast path for end-to-end encrypted frames. `WebSocketController` has
    /// already validated the outer envelope; the relay cannot inspect the
    /// ciphertext, so preserve the original bytes instead of base64 decoding
    /// and JSON re-encoding them.
    @discardableResult
    func handleEncryptedFrame(
        _ data: Data,
        kind: RelayFrameKind,
        pairId: String,
        sender: DeviceType,
        sourceWebSocket: WebSocket
    ) async -> Bool {
        let target: DeviceType = sender == .host ? .viewer : .host
        let isConnected = if target == .host {
            await connectionHub.isHostConnected(pairId: pairId)
        } else {
            await connectionHub.isViewerConnected(pairId: pairId)
        }

        guard isConnected else {
            logger.debug("Encrypted relay target is not connected", metadata: [
                "pairId": "\(pairId)",
                "target": "\(target)",
            ])
            return false
        }

        logger.trace("Relaying raw encrypted frame", metadata: [
            "pairId": "\(pairId)",
            "bytes": "\(data.count)",
        ])
        let sent = await connectionHub.sendRawEncryptedFrame(
            data, kind: kind, to: pairId, deviceType: target,
            sender: sender, sourceWebSocket: sourceWebSocket
        )
        if sent {
            await metricsService.incrementMessagesRelayed()
        }
        return sent
    }

    /// Handle incoming message from host
    func handleHostMessage(_ message: WebSocketMessage, pairId: String) async {
        logger.info("Host message received", metadata: ["pairId": "\(pairId)", "type": "\(message.messageType)"])

        switch message {
        case let .registerHost(registration):
            logger.info("Host registering", metadata: ["deviceId": "\(registration.deviceId)"])
            await handleHostRegistration(registration, pairId: pairId)

        case let .encrypted(encryptedMessage):
            // Pass through encrypted messages - server cannot decrypt or see message type.
            // Only count successfully-relayable messages: gate on the peer being connected,
            // matching the symmetric viewer→host branch below. Otherwise we'd inflate the
            // counter when the peer is offline (push notifications go out via `.encryptedPush`).
            if await connectionHub.isViewerConnected(pairId: pairId) {
                await metricsService.incrementMessagesRelayed()
                logger.trace("Relaying encrypted message to viewer")
                await connectionHub.send(.encrypted(encryptedMessage), to: pairId, deviceType: .viewer)
            } else {
                logger.debug("Viewer not connected, dropping encrypted relay message")
            }

        case let .encryptedPush(payload):
            // iOS alerts use APNs even while the Viewer socket is connected.
            logger.info("Received encrypted push payload")
            let destination = await pairingService.getPushToken(for: pairId) ?? ""
            await pushQueue?.enqueue(payload: payload, pairId: pairId, destination: destination)

        case .ping:
            await connectionHub.send(.pong, to: pairId, deviceType: .host)

        default:
            // All sensitive messages (hookEvent, sessionState, commandResponse, terminalStream)
            // must be sent encrypted. Reject unencrypted versions.
            logger.warning("Rejected unencrypted message that should be encrypted", metadata: ["type": "\(message.messageType)"])
        }
    }

    /// Handle incoming message from viewer
    func handleViewerMessage(_ message: WebSocketMessage, pairId: String) async {
        logger.info("Viewer message received", metadata: ["pairId": "\(pairId)", "type": "\(message.messageType)"])

        switch message {
        case let .registerViewer(registration):
            logger.info("Viewer registering", metadata: ["deviceId": "\(registration.deviceId)"])
            await handleViewerRegistration(registration, pairId: pairId)

        case .requestSessionState:
            // Forward request to host (this is a control message, not sensitive)
            let isHostConnected = await connectionHub.isHostConnected(pairId: pairId)
            logger.info("Viewer requesting session state", metadata: ["hostConnected": "\(isHostConnected)"])
            await connectionHub.send(.requestSessionState, to: pairId, deviceType: .host)

        case let .registerPushToken(tokenMessage):
            // Store push token for this pair
            logger.info("Viewer registering push token", metadata: ["pairId": "\(pairId)"])
            await pairingService.registerPushToken(tokenMessage.deviceToken, for: pairId)
            let response = PushTokenRegisteredMessage(success: true)
            await connectionHub.send(.pushTokenRegistered(response), to: pairId, deviceType: .viewer)

        case let .encrypted(encryptedMessage):
            // Pass through encrypted messages to host - server cannot decrypt or see message type
            if await connectionHub.isHostConnected(pairId: pairId) {
                await metricsService.incrementMessagesRelayed()
                logger.trace("Relaying encrypted message to host")
                await connectionHub.send(.encrypted(encryptedMessage), to: pairId, deviceType: .host)
            } else {
                // Host not connected - encrypted commands will fail
                logger.warning("Host not connected, cannot relay encrypted command")
                // Note: We can't send a proper error response since we don't know the command ID
                // and can't encrypt the response. The viewer client will timeout and handle this case.
            }

        case .ping:
            await connectionHub.send(.pong, to: pairId, deviceType: .viewer)

        default:
            // All sensitive messages (command) must be sent encrypted.
            // Reject unencrypted versions.
            logger.warning("Rejected unencrypted message that should be encrypted", metadata: ["type": "\(message.messageType)"])
        }
    }

    // MARK: - Registration Handlers

    private func recommendedTransportConfig(pairId: String, deviceType: DeviceType) async -> RelayTransportConfig {
        guard let accessService else {
            return RelayTransportConfig.recommended(rateLimitBitsPerSecond: nil)
        }
        guard let accountID = await connectionHub.getConnection(pairId: pairId, deviceType: deviceType)?.principal?.accountID else {
            return .legacyDefault
        }
        do {
            let bps = try await accessService.accountRateLimitBitsPerSecond(accountID: accountID)
            return RelayTransportConfig.recommended(rateLimitBitsPerSecond: bps)
        } catch {
            return .legacyDefault
        }
    }

    private func handleHostRegistration(_ registration: RegisterHostMessage, pairId: String) async {
        await connectionHub.setTransportVersion(
            registration.relayTransportVersion,
            maxChunkBytes: registration.maxRelayTransportChunkBytes,
            pairId: pairId,
            deviceType: .host
        )
        // Store host's public key, username, and current device name for the pair.
        // Updating the name here lets the host change its display name and have
        // viewers pick it up on the next connection without re-pairing.
        await pairingService.updateHostRegistration(
            pairId: pairId,
            publicKey: registration.publicKey,
            publicKeyId: registration.publicKeyId,
            username: registration.username,
            deviceName: registration.deviceName
        )

        let viewerDeviceName = await pairingService.getViewerDeviceName(pairId: pairId)
        let isViewerConnected = await connectionHub.isViewerConnected(pairId: pairId)

        // Get viewer public key if available
        let viewerKeyInfo = await pairingService.getViewerPublicKey(pairId: pairId)
        let transportConfig = await recommendedTransportConfig(pairId: pairId, deviceType: .host)
        await connectionHub.recordSentTransportConfig(transportConfig, pairId: pairId, deviceType: .host)

        logger.info("Host registration complete", metadata: [
            "pairId": "\(pairId)",
            "viewerConnected": "\(isViewerConnected)",
            "viewerDeviceName": "\(viewerDeviceName ?? "none")",
            "hasViewerPublicKey": "\(viewerKeyInfo != nil)",
        ])

        let response = HostRegisteredMessage(
            success: true,
            viewerDeviceName: viewerDeviceName,
            viewerPublicKey: viewerKeyInfo?.key,
            viewerPublicKeyId: viewerKeyInfo?.keyId,
            relayTransportVersion: RelayTransportFrame.version,
            relayTransportConfig: transportConfig
        )

        await connectionHub.send(.hostRegistered(response), to: pairId, deviceType: .host)

        // Always notify viewer that host has connected (with public key for E2EE)
        // This is needed because the initial notifyConnection is called before registration
        // when we don't have the public key yet
        let hostConnectedMessage = ViewerConnectedMessage(
            publicKey: registration.publicKey,
            publicKeyId: registration.publicKeyId,
            deviceName: registration.deviceName,
            connectionID: await connectionHub.getConnection(pairId: pairId, deviceType: .host)?.id
        )
        logger.info("Notifying viewer that host registered with public key")
        await connectionHub.send(.hostConnected(hostConnectedMessage), to: pairId, deviceType: .viewer)

        // Notify host if viewer is already connected (only if we have their public key)
        if isViewerConnected, let viewerKeyInfo {
            logger.info("Notifying host that viewer is connected, requesting session state")
            let connectedMessage = ViewerConnectedMessage(
                publicKey: viewerKeyInfo.key,
                publicKeyId: viewerKeyInfo.keyId,
                deviceName: viewerDeviceName,
                connectionID: await connectionHub.getConnection(pairId: pairId, deviceType: .viewer)?.id
            )
            await connectionHub.send(.viewerConnected(connectedMessage), to: pairId, deviceType: .host)
            // Also request current session state from host
            await connectionHub.send(.requestSessionState, to: pairId, deviceType: .host)
        }
    }

    private func handleViewerRegistration(_ registration: RegisterViewerMessage, pairId: String) async {
        await connectionHub.setTransportVersion(
            registration.relayTransportVersion,
            maxChunkBytes: registration.maxRelayTransportChunkBytes,
            pairId: pairId,
            deviceType: .viewer
        )
        // Store viewer's public key and current device name for the pair.
        // Updating the name here lets the user rename their iOS device in
        // settings and have hosts pick up the new name on the next reconnect.
        await pairingService.updateViewerRegistration(
            pairId: pairId,
            publicKey: registration.publicKey,
            publicKeyId: registration.publicKeyId,
            deviceName: registration.deviceName
        )

        let hostDeviceName = await pairingService.getHostDeviceName(pairId: pairId)
        let hostUsername = await pairingService.getHostUsername(pairId: pairId)
        let isHostConnected = await connectionHub.isHostConnected(pairId: pairId)

        // Get host public key if available
        let hostKeyInfo = await pairingService.getHostPublicKey(pairId: pairId)
        let transportConfig = await recommendedTransportConfig(pairId: pairId, deviceType: .viewer)
        await connectionHub.recordSentTransportConfig(transportConfig, pairId: pairId, deviceType: .viewer)

        logger.info("Viewer registration complete", metadata: [
            "pairId": "\(pairId)",
            "hostConnected": "\(isHostConnected)",
            "hostDeviceName": "\(hostDeviceName ?? "none")",
            "hasHostPublicKey": "\(hostKeyInfo != nil)",
        ])

        let response = ViewerRegisteredMessage(
            success: true,
            hostDeviceName: hostDeviceName,
            hostPublicKey: hostKeyInfo?.key,
            hostPublicKeyId: hostKeyInfo?.keyId,
            hostUsername: hostUsername,
            relayTransportVersion: RelayTransportFrame.version,
            relayTransportConfig: transportConfig
        )

        await connectionHub.send(.viewerRegistered(response), to: pairId, deviceType: .viewer)

        // Always notify host that viewer has connected (with public key for E2EE)
        // This is needed because the initial notifyConnection is called before registration
        // when we don't have the public key yet
        let viewerConnectedMessage = ViewerConnectedMessage(
            publicKey: registration.publicKey,
            publicKeyId: registration.publicKeyId,
            deviceName: registration.deviceName,
            connectionID: await connectionHub.getConnection(pairId: pairId, deviceType: .viewer)?.id
        )
        logger.info("Notifying host that viewer registered with public key")
        await connectionHub.send(.viewerConnected(viewerConnectedMessage), to: pairId, deviceType: .host)

        // Notify viewer if host is already connected (only if we have their public key)
        if isHostConnected, let hostKeyInfo {
            logger.info("Notifying viewer that host is connected, requesting session state")
            let connectedMessage = ViewerConnectedMessage(
                publicKey: hostKeyInfo.key,
                publicKeyId: hostKeyInfo.keyId,
                deviceName: hostDeviceName,
                connectionID: await connectionHub.getConnection(pairId: pairId, deviceType: .host)?.id
            )
            await connectionHub.send(.hostConnected(connectedMessage), to: pairId, deviceType: .viewer)
            // Also request current session state from host
            await connectionHub.send(.requestSessionState, to: pairId, deviceType: .host)
        }
    }
}
