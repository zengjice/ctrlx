import CtrlxNetworking
import Vapor

/// Handles WebSocket connections for real-time communication
struct WebSocketController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        routes.get("ws") { req -> Response in
            let response = Response(status: .switchingProtocols)
            response.upgrader = RelayWebSocketUpgrader { socket in
                handleWebSocketUpgrade(req: req, ws: socket)
            }
            return response
        }
    }

    /// Handle WebSocket upgrade
    /// WS /api/ws?pairId=xxx&deviceType=host|viewer&deviceId=xxx
    @Sendable
    func handleWebSocketUpgrade(req: Request, ws: WebSocket) {
        let inbound = RelayInboundQueue()
        // Heartbeats must not wait behind rate-shaped bulk transfers. This lane
        // is bounded and uses the same authentication/validation barrier.
        let heartbeats = RelayInboundQueue(maximumPendingFrames: 32, maximumPendingBytes: 32 * 4_096, maximumUnvalidatedBytes: 4_096)
        let metered = req.application.relayAccess != nil
        // Retain services for cleanup, which may finish after Application storage
        // has been cleared during server shutdown.
        let connectionHub = req.application.connectionHub
        let relayService = req.application.relayService
        let relayAccess = req.application.relayAccess

        // Use WebSocketKit's SYNCHRONOUS callbacks on the event loop. Its async
        // overload starts an independent Task per frame and can reorder traffic.
        // Install both before the upgrade callback returns, including validation.
        let receive: @Sendable (WebSocket, RelayInboundFrame) -> Void = { socket, frame in
            let isHeartbeat = metered && frame.data.count <= 4_096 &&
                (try? JSONDecoder().decode(WebSocketMessage.self, from: frame.data)).map {
                    if case .ping = $0 {
                        return true
                    }
                    return false
                } == true
            if (isHeartbeat ? heartbeats : inbound).enqueue(frame) == .overflow {
                req.logger.warning("Closing WebSocket: inbound relay queue exceeded its limit")
                // Never continue a terminal stream with missing bytes.
                socket.close(code: .policyViolation, promise: nil)
            }
        }
        ws.onText { socket, text in receive(socket, .init(data: Data(text.utf8), kind: .text)) }
        ws.onBinary { socket, buffer in receive(socket, .init(data: Data(buffer: buffer), kind: .binary)) }

        // One worker owns validation, ordered forwarding, and final cleanup for
        // this socket. There are no per-frame Tasks or parallel replay paths.
        let worker = Task {
            let connectedAccountID = await handleConnection(req: req, ws: ws, inbound: inbound, heartbeats: heartbeats)
            inbound.finish()
            heartbeats.finish()
            if let relayAccess, let connectedAccountID {
                // Flush outside the cancelled worker task so disconnect durability
                // completes even when ws.onClose cancels `worker`.
                await Task { await relayAccess.flush(account: connectedAccountID) }.value
            }
            if
                let pairId = req.query[String.self, at: "pairId"],
                let type = req.query[String.self, at: "deviceType"],
                let deviceType = DeviceType(rawValue: type) {
                let removed = await connectionHub.unregisterIfCurrent(
                    pairId: pairId, deviceType: deviceType, webSocket: ws
                )
                if removed {
                    await relayService.notifyConnection(
                        pairId: pairId, deviceType: deviceType, connected: false
                    )
                    req.logger.info("WebSocket disconnected: \(deviceType) for pair \(pairId)")
                }
            }
        }
        ws.onClose.whenComplete { _ in
            inbound.finish()
            heartbeats.finish()
            worker.cancel()
        }
    }

    private func handleConnection(req: Request, ws: WebSocket, inbound: RelayInboundQueue, heartbeats: RelayInboundQueue) async -> String? {
        guard !Task.isCancelled, !inbound.isFinished, !ws.isClosed else { return nil }
        // Extract query parameters
        guard
            let pairId = req.query[String.self, at: "pairId"],
            let deviceTypeString = req.query[String.self, at: "deviceType"],
            let deviceType = DeviceType(rawValue: deviceTypeString),
            let deviceId = req.query[String.self, at: "deviceId"]
        else {
            req.logger.warning("WebSocket connection rejected: missing parameters")
            try? await ws.close(code: .policyViolation)
            return nil
        }

        // Optional server-side minimum-client-version gate (issue #659). The client
        // reports its marketing version in the pre-E2EE `clientVersion` query param;
        // a client below the configured minimum is refused here — before the
        // connection is registered or any message is processed — with a typed
        // CLIENT_TOO_OLD error, then the socket is closed (mirroring the invalidPair
        // / subscriptionRequired rejection flow). Disabled (nil) unless
        // MIN_CLIENT_VERSION is set, so self-hosting is unaffected. This can only
        // enforce against clients new enough to report a version; older builds send
        // none and follow the gate's `rejectUnknown` policy (default: allowed).
        if let gate = req.application.minClientVersionGate {
            let clientVersion = req.query[String.self, at: "clientVersion"]
            if !gate.allows(clientVersion: clientVersion) {
                req.logger.info(
                    "WebSocket connection rejected: client version \(clientVersion ?? "<none>") below minimum \(gate.minVersion) (\(deviceType) for pair \(pairId))"
                )
                let errorMessage = WebSocketMessage.error(.clientTooOld(minVersion: gate.minVersion))
                if let data = try? JSONEncoder().encode(errorMessage) {
                    try? await ws.send(raw: data, opcode: .text)
                }
                try? await ws.close(code: .policyViolation)
                return nil
            }
        }

        let pairingService = req.application.pairingService
        let connectionHub = req.application.connectionHub
        let relayService = req.application.relayService
        let licensingService = req.application.licensingService
        let metricsService = req.application.metricsService

        // Reject connections from blocked device types (for E2E testing).
        // This prevents auto-reconnection while the test verifies server-side state.
        if await connectionHub.isBlocked(deviceType: deviceType) {
            req.logger.info("WebSocket connection rejected: \(deviceType) is blocked")
            try? await ws.close(code: .goingAway)
            return nil
        }

        guard !Task.isCancelled, !inbound.isFinished, !ws.isClosed else { return nil }

        let access = req.application.relayAccess
        let principal: RelayPrincipal?
        do {
            if let access {
                principal = try await req.application.relayAccessLimits.authenticate(
                    req, using: access, operation: "connect", limit: 120,
                    pairID: pairId, role: deviceType.rawValue, deviceID: deviceId
                )
            } else {
                principal = nil
            }
            if let access, let principal {
                let quota = try await access.admit(principal, bytes: 0)
                if quota.remainingBytes == 0 {
                    throw RelayAccessFailure(code: .quotaExceeded, message: "Relay monthly traffic quota is exhausted.", quota: quota)
                }
            }
        } catch is CancellationError {
            return nil
        } catch {
            guard !Task.isCancelled, !inbound.isFinished, !ws.isClosed else { return nil }
            let failure = relayAccessFailure(error, using: access)
            let message = WebSocketMessage.error(ErrorMessage(
                code: failure.code.rawValue,
                message: failure.message,
                recoverable: false,
                relayAccess: failure
            ))
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(message) {
                try? await ws.send(raw: data, opcode: .text)
            }
            try? await ws.close(code: .policyViolation)
            return nil
        }

        // Validate before replacing any existing connection.
        let validPair = await pairingService.isValidPair(pairId: pairId)
        guard principal != nil || validPair else {
            req.logger.warning("WebSocket connection rejected: invalid pairId \(pairId)")
            _ = await connectionHub.unregisterIfCurrent(
                pairId: pairId,
                deviceType: deviceType,
                webSocket: ws
            )
            let errorMessage = WebSocketMessage.error(.invalidPair())
            if let data = try? JSONEncoder().encode(errorMessage) {
                try? await ws.send(raw: data, opcode: .text)
            }
            try? await ws.close(code: .policyViolation)
            return nil
        }
        guard !Task.isCancelled, !inbound.isFinished, !ws.isClosed else { return nil }

        if let principal {
            let budget = req.application.relayAccessLimits.ingressBudget
            guard
                inbound.configureAccountBudget(budget, account: principal.accountID),
                heartbeats.configureAccountBudget(budget, account: principal.accountID) else {
                try? await ws.close(code: .policyViolation)
                return principal.accountID
            }
        }

        // Register exactly once. The FIFO keeps early frames buffered until this
        // socket is registered and validated, so message handling never needs to
        // mutate connection ownership.
        let connection = Connection(
            pairId: pairId,
            deviceType: deviceType,
            deviceId: deviceId,
            webSocket: ws,
            principal: principal,
            stopReceiving: {
                inbound.finish()
                heartbeats.finish()
            }
        )
        await connectionHub.register(connection)
        req.logger.info("WebSocket connected: \(deviceType) for pair \(pairId)")

        // Hosted-relay gate for hosts (viewers are never gated). Mirrors the
        // invalidPair rejection flow above.
        if deviceType == .host {
            // Migration safety net for grandfathered pairings: an ACTIVE
            // (completed) pair that predates licensing being enabled — or predates
            // trial-on-pairing — has no trial record. Start it on connect so such a
            // host begins its trial rather than getting ungated `.preTrial` access
            // forever. Gated to active pairs via `getPair` (nil for pending pairs),
            // so a pending pair connecting mid-pairing still never starts a trial —
            // that stays `completePairing`'s job. Idempotent no-op for normal new
            // pairings (trial already started) and for expired trials.
            if let pair = await pairingService.getPair(pairId: pairId) {
                await licensingService.startTrialIfNeeded(hostDeviceId: pair.hostDeviceId)
            }

            let entitlement = await licensingService
                .checkEntitlement(hostDeviceId: deviceId)
            if !entitlement.isAllowed {
                req.logger.info("WebSocket host rejected: subscription required for pair \(pairId)")
                await metricsService.incrementBlockedHostAttempts()
                _ = await connectionHub.unregisterIfCurrent(
                    pairId: pairId,
                    deviceType: deviceType,
                    webSocket: ws
                )
                let errorMessage = WebSocketMessage.error(.subscriptionRequired())
                if let data = try? JSONEncoder().encode(errorMessage) {
                    try? await ws.send(raw: data, opcode: .text)
                }
                await connectionHub.send(.hostSubscriptionInactive, to: pairId, deviceType: .viewer)
                try? await ws.close(code: .policyViolation)
                // Gate is left closed: any frames buffered during the check are dropped.
                return principal?.accountID
            }
        }

        // Validation passed. Early and live traffic now have the SAME consumer.
        // The connection notification is a barrier behind the early frames.
        inbound.activate()
        heartbeats.activate()
        async let heartbeatWorker: Void = heartbeats.consume { event in
            guard
                !Task.isCancelled, !ws.isClosed, !heartbeats.isFinished,
                case let .frame(frame) = event else { return }
            await handleIncomingMessage(
                frame: frame, ws: ws, pairId: pairId, deviceType: deviceType,
                connectionHub: connectionHub, relayService: relayService,
                access: access, principal: principal, pairingService: pairingService,
                limits: req.application.relayAccessLimits, logger: req.logger, metrics: metricsService
            )
        }
        await inbound.consume { event in
            guard !Task.isCancelled, !ws.isClosed, !inbound.isFinished else { return }
            switch event {
            case let .frame(frame):
                await handleIncomingMessage(
                    frame: frame,
                    ws: ws,
                    pairId: pairId,
                    deviceType: deviceType,
                    connectionHub: connectionHub,
                    relayService: relayService,
                    access: access,
                    principal: principal,
                    pairingService: pairingService,
                    limits: req.application.relayAccessLimits,
                    logger: req.logger,
                    metrics: metricsService
                )
            case .connected:
                guard await connectionHub.isCurrent(pairId: pairId, deviceType: deviceType, webSocket: ws) else { return }
                await relayService.notifyConnection(pairId: pairId, deviceType: deviceType, connected: true)
            }
        }
        heartbeats.finish()
        await heartbeatWorker
        return principal?.accountID
    }
}

// MARK: - Message Handling

private func handleIncomingMessage(
    frame: RelayInboundFrame,
    ws: WebSocket,
    pairId: String,
    deviceType: DeviceType,
    connectionHub: ConnectionHub,
    relayService: RelayService,
    access: RelayAccessService?,
    principal: RelayPrincipal?,
    pairingService: PairingService,
    limits: RelayAccessLimits,
    logger: Logger,
    metrics: MetricsService
) async {
    // A replaced half-open socket may still deliver a frame after its successor
    // registered. It must never reclaim routing or relay stale traffic.
    guard await connectionHub.isCurrent(pairId: pairId, deviceType: deviceType, webSocket: ws) else {
        logger.debug("Ignoring frame from stale \(deviceType) WebSocket for pair \(pairId)")
        return
    }

    do {
        await metrics.observe(.socketQueue, since: frame.receivedAt)
        let data = frame.data
        if RelayTransportFrame.recognizes(data) {
            let target: DeviceType = deviceType == .host ? .viewer : .host
            guard
                frame.kind == .binary,
                let sourceConnection = await connectionHub.getConnection(pairId: pairId, deviceType: deviceType),
                sourceConnection.relayTransportVersion == RelayTransportFrame.version,
                let destination = await connectionHub.getConnection(pairId: pairId, deviceType: target),
                destination.relayTransportVersion == RelayTransportFrame.version else {
                try await ws.close(code: .policyViolation)
                return
            }
            let acceptedChunkBytes = min(sourceConnection.maxTransportChunkBytes, destination.maxTransportChunkBytes)
            let chunk = try RelayTransportFrame(decoding: data, maxChunkBytes: acceptedChunkBytes)
            guard !chunk.isAcknowledgement else {
                try await ws.close(code: .policyViolation)
                return
            }
            // ACK bytes are Relay egress too; every class shares this budget.
            let billedBytes = data.count + RelayTransportFrame.headerBytes
            var chargedQuota: RelayQuotaStatus?
            if let access, let principal {
                let started = ContinuousClock.now
                try await access.pace(principal, bytes: billedBytes)
                await metrics.observe(.pacing, since: started)
                try Task.checkCancellation()
                guard
                    !ws.isClosed, await connectionHub.isCurrent(pairId: pairId, deviceType: deviceType, webSocket: ws),
                    await connectionHub.isCurrent(pairId: pairId, deviceType: target, webSocket: destination.webSocket) else {
                    try await ws.close(code: .goingAway)
                    return
                }
                let ledgerStarted = ContinuousClock.now
                chargedQuota = try await access.admit(principal, bytes: billedBytes)
                await metrics.observe(.ledger, since: ledgerStarted)
            }
            let started = ContinuousClock.now
            guard try await connectionHub.forwardTransportChunk(data, frame: chunk, pairId: pairId, sender: deviceType, source: ws, expectedTarget: destination.webSocket) else {
                try await ws.close(code: .goingAway)
                return
            }
            await metrics.observe(.forwarding, since: started)
            await metrics.incrementMessagesRelayed()
            await metrics.recordTransportBytes(billedBytes, chunk: true)
            if let quota = chargedQuota, quota.remainingBytes == 0, let principal {
                await connectionHub.rejectAccess(
                    RelayAccessFailure(code: .quotaExceeded, message: "Relay monthly traffic quota is exhausted.", quota: quota),
                    pairID: pairId, accountID: principal.accountID, sourceWebSocket: ws
                )
            }
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if
            let rawEncryptedFrame = try RelayMessageEnvelope.rawEncryptedFrame(
                in: data,
                using: decoder
            ) {
            var chargedQuota: RelayQuotaStatus?
            if let access, let principal {
                let target: DeviceType = deviceType == .host ? .viewer : .host
                guard await connectionHub.getConnection(pairId: pairId, deviceType: target) != nil else { return }
                let started = ContinuousClock.now
                try await access.pace(principal, bytes: data.count)
                await metrics.observe(.pacing, since: started)
                try Task.checkCancellation()
                guard
                    !ws.isClosed,
                    await connectionHub.isCurrent(pairId: pairId, deviceType: deviceType, webSocket: ws),
                    await connectionHub.getConnection(pairId: pairId, deviceType: target) != nil else { return }
                let startedLedger = ContinuousClock.now
                chargedQuota = try await access.admit(principal, bytes: data.count)
                await metrics.observe(.ledger, since: startedLedger)
            }
            let startedForwarding = ContinuousClock.now
            let sent = await relayService.handleEncryptedFrame(
                rawEncryptedFrame,
                kind: frame.kind,
                pairId: pairId,
                sender: deviceType,
                sourceWebSocket: ws
            )
            await metrics.observe(.forwarding, since: startedForwarding)
            if sent {
                await metrics.recordTransportBytes(data.count)
            }
            if let quota = chargedQuota, quota.remainingBytes == 0, let principal {
                await connectionHub.rejectAccess(
                    RelayAccessFailure(code: .quotaExceeded, message: "Relay monthly traffic quota is exhausted.", quota: quota),
                    pairID: pairId,
                    accountID: principal.accountID,
                    sourceWebSocket: ws
                )
            }
            return
        }
        if access != nil, data.count > 4_096 {
            throw RelayAccessFailure(code: .accessDenied, message: "Relay control message is too large.")
        }
        if access != nil {
            try await limits.check("control:" + pairId + deviceType.rawValue, limit: 120)
        }
        let message = try decoder.decode(WebSocketMessage.self, from: data)
        if let access, let principal {
            let quota = try await access.admit(principal, bytes: 0)
            if quota.remainingBytes == 0 {
                throw RelayAccessFailure(code: .quotaExceeded, message: "Relay monthly traffic quota is exhausted.", quota: quota)
            }
            if let pair = try await access.updatePair(principal, message: message) {
                await pairingService.installPair(pair)
            }
        }

        switch deviceType {
        case .host:
            await relayService.handleHostMessage(message, pairId: pairId)
        case .viewer:
            await relayService.handleViewerMessage(message, pairId: pairId)
        }
    } catch is CancellationError {
        return
    } catch is RelayTransportError {
        try? await ws.close(code: .policyViolation)
    } catch {
        guard !Task.isCancelled, !ws.isClosed else { return }
        if let principal {
            guard await connectionHub.isCurrent(pairId: pairId, deviceType: deviceType, webSocket: ws) else { return }
            await connectionHub.rejectAccess(relayAccessFailure(error, using: access), pairID: pairId, accountID: principal.accountID, sourceWebSocket: ws)
        }
        logger.error("Failed to handle WebSocket message: \(error)")
    }
}

/// Decodes only the outer encrypted wrapper. Ciphertext remains a String, so
/// the relay avoids the full Data base64 decode/encode round trip while still
/// rejecting malformed wrappers before forwarding their original bytes.
struct RelayMessageEnvelope: Decodable {
    private enum CodingKeys: String, CodingKey {
        case type
        case payload
    }

    private struct EncryptedMessagePayload: Decodable {
        let payload: OpaqueEncryptedPayload
    }

    private struct OpaqueEncryptedPayload: Decodable {
        let ciphertext: String
        let senderKeyId: String
        let version: Int
    }

    let isValidatedEncrypted: Bool

    /// Returns the caller's original `Data` value for a validated encrypted
    /// envelope. No JSON encoder or base64 decoder touches the payload.
    static func rawEncryptedFrame(in data: Data, using decoder: JSONDecoder) throws -> Data? {
        let envelope = try decoder.decode(Self.self, from: data)
        return envelope.isValidatedEncrypted ? data : nil
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        guard type == "encrypted" else {
            self.isValidatedEncrypted = false
            return
        }

        let wrapper = try container.decode(EncryptedMessagePayload.self, forKey: .payload)
        let encrypted = wrapper.payload
        guard
            Self.isValidBase64(encrypted.ciphertext),
            !encrypted.senderKeyId.isEmpty,
            encrypted.version > 0
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .payload,
                in: container,
                debugDescription: "Invalid encrypted relay wrapper"
            )
        }
        self.isValidatedEncrypted = true
    }

    private static func isValidBase64(_ value: String) -> Bool {
        let bytes = value.utf8
        guard !bytes.isEmpty, bytes.count.isMultiple(of: 4) else { return false }

        var paddingCount = 0
        var sawPadding = false
        for byte in bytes {
            if byte == 0x3D { // =
                sawPadding = true
                paddingCount += 1
                guard paddingCount <= 2 else { return false }
            } else {
                guard !sawPadding, isBase64Byte(byte) else { return false }
            }
        }
        return true
    }

    private static func isBase64Byte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x41...0x5A,
             0x61...0x7A,
             0x30...0x39,
             0x2B,
             0x2F:
            true
        default:
            false
        }
    }
}

// MARK: - Device Type

enum DeviceType: String {
    case host
    case viewer
}

enum RelayFrameKind: Sendable, Equatable {
    case text
    case binary
}
