import CtrlxCore
import CtrlxNetworking
import Foundation
import Logging
import Network

/// Abstract bidirectional TCP byte stream used by `HostEgressGateway` so real
/// `NWConnection` dialing and deterministic unit-test fakes share identical code paths.
public protocol EgressOutboundStream: Sendable {
    func read(maxBytes: Int) async throws -> EgressReadResult
    func write(_ data: Data) async throws
    func finishWriting() async
    func close() async
    func setOnFailure(_ handler: (@Sendable () -> Void)?)
}

public extension EgressOutboundStream {
    func finishWriting() async { }
    func setOnFailure(_: (@Sendable () -> Void)?) { }
}

/// Live `NWConnection`-backed outbound stream (direct pinned IP or via HTTP/SOCKS5 upstream).
final package class NWEgressOutboundStream: EgressOutboundStream, @unchecked Sendable {
    private let connection: NWConnection
    private let lock = NSLock()
    private var initialBuffered: Data

    package init(connection: NWConnection, initialBuffered: Data = Data()) {
        self.connection = connection
        self.initialBuffered = initialBuffered
    }

    package func read(maxBytes: Int) async throws -> EgressReadResult {
        let buffered: Data? = lock.withLock {
            guard !initialBuffered.isEmpty else { return nil }
            let take = min(maxBytes, initialBuffered.count)
            let chunk = Data(initialBuffered.prefix(take))
            initialBuffered.removeFirst(take)
            return chunk
        }
        if let buffered {
            return EgressReadResult(data: buffered, isEOF: false)
        }
        return try await EgressConnectionIO.receiveChunk(from: connection, minLength: 1, maxLength: maxBytes)
    }

    package func write(_ data: Data) async throws {
        try await EgressConnectionIO.sendAll(data, on: connection)
    }

    package func finishWriting() async {
        await EgressConnectionIO.sendEOF(on: connection)
    }

    package func setOnFailure(_ handler: (@Sendable () -> Void)?) {
        if let handler {
            EgressConnectionIO.watchTerminalFailure(on: connection, onFailure: handler)
        } else {
            EgressConnectionIO.clearTerminalFailureObserver(on: connection)
        }
    }

    package func close() async {
        EgressConnectionIO.clearTerminalFailureObserver(on: connection)
        connection.cancel()
    }
}

/// Concrete dial target constructed after Host A policy + route validation.
public enum EgressDialPlan: Sendable, Equatable {
    case directPinnedIP(ip: String, port: UInt16)
    case httpConnectUpstream(upstream: EgressUpstreamEndpoint, targetHost: String, targetPort: UInt16)
    case socks5Upstream(upstream: EgressUpstreamEndpoint, targetHost: String, targetPort: UInt16)
}

/// Live dialer supporting direct pinned-IP TCP, HTTP CONNECT upstream (e.g. Host A Surge),
/// and SOCKS5 `ATYP=0x03` domain upstream.
public enum EgressLiveDialer {
    public static func dial(_ plan: EgressDialPlan, queue: DispatchQueue) async throws -> any EgressOutboundStream {
        switch plan {
        case let .directPinnedIP(ip, port):
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                throw EgressConnectionError.failed("Invalid target port \(port).")
            }
            let conn = NWConnection(host: NWEndpoint.Host(ip), port: nwPort, using: EgressConnectionIO.makeTCPParameters())
            do {
                try await EgressConnectionIO.start(conn, queue: queue, timeoutSeconds: EgressLimits.openAckTimeoutSeconds)
                return NWEgressOutboundStream(connection: conn)
            } catch {
                conn.cancel()
                throw error
            }

        case let .httpConnectUpstream(upstream, targetHost, targetPort):
            guard let nwPort = NWEndpoint.Port(rawValue: upstream.port) else {
                throw EgressConnectionError.failed("Invalid upstream port \(upstream.port).")
            }
            let conn = NWConnection(host: NWEndpoint.Host(upstream.host), port: nwPort, using: EgressConnectionIO.makeTCPParameters())
            do {
                try await EgressConnectionIO.start(conn, queue: queue, timeoutSeconds: EgressLimits.openAckTimeoutSeconds)
                let request = "CONNECT \(targetHost):\(targetPort) HTTP/1.1\r\nHost: \(targetHost):\(targetPort)\r\nProxy-Connection: Keep-Alive\r\n\r\n"
                try await EgressConnectionIO.sendAll(Data(request.utf8), on: conn)
                var buffer = Data()
                let headerBytes = try await EgressConnectionIO.readHTTPHeaderBlock(
                    from: conn,
                    buffer: &buffer,
                    maxBytes: EgressLimits.maxControlHeaderBytes
                )
                // swiftlint:disable:next optional_data_string_conversion - Read the status even if unused headers contain non-UTF-8 bytes.
                let headerText = String(decoding: headerBytes, as: UTF8.self)
                let statusLine = headerText.split(separator: "\r\n", maxSplits: 1).first ?? ""
                let parts = statusLine.split(separator: " ", maxSplits: 2)
                guard parts.count >= 2, parts[1] == "200" else {
                    throw EgressConnectionError.failed("Upstream HTTP proxy rejected CONNECT: \(statusLine)")
                }
                return NWEgressOutboundStream(connection: conn, initialBuffered: buffer)
            } catch {
                conn.cancel()
                throw error
            }

        case let .socks5Upstream(upstream, targetHost, targetPort):
            guard let nwPort = NWEndpoint.Port(rawValue: upstream.port) else {
                throw EgressConnectionError.failed("Invalid upstream port \(upstream.port).")
            }
            let hostBytes = Array(targetHost.utf8)
            guard hostBytes.count <= 255 else {
                throw EgressConnectionError.protocolViolation("Hostname too long for SOCKS5.")
            }
            let conn = NWConnection(host: NWEndpoint.Host(upstream.host), port: nwPort, using: EgressConnectionIO.makeTCPParameters())
            do {
                try await EgressConnectionIO.start(conn, queue: queue, timeoutSeconds: EgressLimits.openAckTimeoutSeconds)
                // Greeting: VER=5, NMETHODS=1, METHOD=0x00 (No Auth for local upstream proxy)
                try await EgressConnectionIO.sendAll(Data([0x05, 0x01, 0x00]), on: conn)
                var buffer = Data()
                let methodReply = try await EgressConnectionIO.readExact(count: 2, from: conn, buffer: &buffer)
                guard methodReply[0] == 0x05, methodReply[1] == 0x00 else {
                    throw EgressConnectionError.failed("Upstream SOCKS5 proxy rejected authentication.")
                }
                var req = Data([0x05, 0x01, 0x00, 0x03, UInt8(hostBytes.count)])
                req.append(contentsOf: hostBytes)
                req.append(UInt8((targetPort >> 8) & 0xFF))
                req.append(UInt8(targetPort & 0xFF))
                try await EgressConnectionIO.sendAll(req, on: conn)

                let head = try await EgressConnectionIO.readExact(count: 4, from: conn, buffer: &buffer)
                guard head[0] == 0x05, head[1] == 0x00 else {
                    throw EgressConnectionError.failed("Upstream SOCKS5 proxy rejected CONNECT (rep=\(head[1])).")
                }
                switch head[3] {
                case 0x01:
                    _ = try await EgressConnectionIO.readExact(count: 4 + 2, from: conn, buffer: &buffer)
                case 0x03:
                    let lenByte = try await EgressConnectionIO.readExact(count: 1, from: conn, buffer: &buffer)
                    _ = try await EgressConnectionIO.readExact(count: Int(lenByte[0]) + 2, from: conn, buffer: &buffer)
                case 0x04:
                    _ = try await EgressConnectionIO.readExact(count: 16 + 2, from: conn, buffer: &buffer)
                default:
                    throw EgressConnectionError.protocolViolation("Unknown SOCKS5 ATYP \(head[3]).")
                }
                return NWEgressOutboundStream(connection: conn, initialBuffered: buffer)
            } catch {
                conn.cancel()
                throw error
            }
        }
    }
}

/// Host A off-MainActor egress gateway actor.
///
/// Design invariants enforced:
/// - Receive loop never blocks on outbound TCP dial or Relay forwarding ACKs (`EgressInboundChannel`).
/// - Every dial and active stream is fenced by `(viewerID, connectionEpoch, isAuthorized)`.
/// - Unified pair-wide byte & message budgets are enforced via `EgressFlowController`.
/// - Revocation or disconnect immediately cancels pending dials and active sockets (`< 200 ms`).
public actor HostEgressGateway {
    public typealias RouteResolver = @Sendable (_ host: String, _ port: UInt16, _ policy: EgressGatewayPolicy, _ localPorts: Set<UInt16>) async -> EgressResolvedRoute
    public typealias DNSResolver = @Sendable (_ host: String, _ port: UInt16) async -> Result<[String], EgressRejectReason>
    public typealias Dialer = @Sendable (_ plan: EgressDialPlan) async throws -> any EgressOutboundStream
    public typealias SendClosure = @Sendable (_ message: EgressTunnelMessage, _ expectedEpoch: UUID) async -> Bool

    public struct ViewerDiagnostics: Sendable, Equatable {
        public let activeStreams: Int
        public let pendingDials: Int
        public let drainingStreams: Int
        public let isAuthorized: Bool
        public let pairUnackedPeerBytes: Int
        public let pairInFlightMessages: Int
        public let totalBytesSent: UInt64
        public let totalBytesReceived: UInt64
    }

    private static let gracefulDrainTimeoutSeconds: TimeInterval = 5
    private static let idleWindowFlushDelayMilliseconds = 25
    private static let defaultControlRetryBackoffsMilliseconds = [20, 50, 100, 200]
    private static let defaultSustainedControlRetryIntervalMilliseconds = 250

    private enum PendingControlKey: Equatable, Sendable {
        case policyUpdate(Bool)
        case close(UInt32, EgressCloseReason)
        case windowUpdate(UInt32, Int)
    }

    private struct PendingControlDispatch: Sendable {
        package let key: PendingControlKey
        package let message: EgressTunnelMessage
        package let send: SendClosure
    }

    final private class IdleFlushBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<Void, Never>?

        package func armIfNeeded(_ factory: () -> Task<Void, Never>) {
            lock.withLock {
                guard task == nil else { return }
                task = factory()
            }
        }

        package func cancel() {
            let current: Task<Void, Never>? = lock.withLock {
                let copy = task
                task = nil
                return copy
            }
            current?.cancel()
        }

        package func clear() {
            lock.withLock {
                task = nil
            }
        }
    }

    private struct PendingDial {
        package let host: String
        package let port: UInt16
        package let initialUpstreamMode: EgressUpstreamMode
        package var routeResolved: Bool
        package var upstreamEndpoint: EgressUpstreamEndpoint?
        package var task: Task<Void, Never>
    }

    private struct ActiveStream {
        package let streamID: UInt32
        package let transport: any EgressOutboundStream
        package let readTask: Task<Void, Never>
        package let writeChannel: EgressInboundChannel<Data>
        package let writeTask: Task<Void, Never>
        package let idleFlush: IdleFlushBox
    }

    private struct DrainingStream {
        package let task: Task<Void, Never>
        package let abort: @Sendable () async -> Void
    }

    final private class ViewerSession {
        package let viewerID: String
        package var epoch: UUID
        package var isAuthorized: Bool
        package var isProtocolFailed = false
        package var maxChunkBytes: Int
        package var send: SendClosure
        package let flow: EgressFlowController
        package let openAckGate = EgressConcurrencyGate(limit: EgressLimits.maxInFlightOpenControls)
        package var inboundChannel: EgressInboundChannel<EgressTunnelMessage>
        package var consumerTask: Task<Void, Never>?
        package var pendingDials: [UInt32: PendingDial] = [:]
        package var activeStreams: [UInt32: ActiveStream] = [:]
        package var drainingStreams: [UUID: DrainingStream] = [:]
        package var pendingCloses: [UInt32: EgressCloseReason] = [:]
        package var pendingWindowUpdates: [UInt32: Int] = [:]
        package var lastWindowControlStreamID: UInt32 = 0
        package var lastCloseControlStreamID: UInt32 = 0
        package var pendingPolicyUpdate: Bool?
        package var controlFlushTask: Task<Void, Never>?

        package init(
            viewerID: String,
            epoch: UUID,
            isAuthorized: Bool,
            maxChunkBytes: Int,
            limits: EgressFlowLimits,
            send: @escaping SendClosure
        ) {
            self.viewerID = viewerID
            self.epoch = epoch
            self.isAuthorized = isAuthorized
            self.maxChunkBytes = maxChunkBytes
            self.send = send
            self.flow = EgressFlowController(limits: limits)
            self.inboundChannel = EgressInboundChannel(capacity: EgressLimits.maxInboundQueuedMessages)
        }
    }

    private let logger = Logger(label: "com.jicezeng.ctrlx.egress.gateway")
    private let networkQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.gateway", qos: .userInitiated)
    private let flowLimits: EgressFlowLimits
    private let controlRetryBackoffsMilliseconds: [Int]
    private let sustainedControlRetryIntervalMilliseconds: Int
    private let routeResolver: RouteResolver
    private let dnsResolver: DNSResolver
    private let dialer: Dialer

    private var policy: EgressGatewayPolicy
    private var selfRelayHosts: Set<String>
    private var localEgressPorts: Set<UInt16>
    private var sessions: [String: ViewerSession] = [:]

    public init(
        policy: EgressGatewayPolicy = EgressGatewayPolicy(),
        selfRelayHosts: Set<String> = [],
        localEgressPorts: Set<UInt16> = [],
        flowLimits: EgressFlowLimits = .default,
        controlRetryBackoffsMilliseconds: [Int] = [20, 50, 100, 200],
        sustainedControlRetryIntervalMilliseconds: Int = 250,
        routeResolver: RouteResolver? = nil,
        dnsResolver: DNSResolver? = nil,
        dialer: Dialer? = nil
    ) {
        self.policy = policy
        self.selfRelayHosts = selfRelayHosts
        self.localEgressPorts = localEgressPorts
        self.flowLimits = flowLimits
        self.controlRetryBackoffsMilliseconds = controlRetryBackoffsMilliseconds.isEmpty
            ? Self.defaultControlRetryBackoffsMilliseconds
            : controlRetryBackoffsMilliseconds
        self.sustainedControlRetryIntervalMilliseconds = max(1, sustainedControlRetryIntervalMilliseconds)
        self.routeResolver = routeResolver ?? { host, port, policy, localPorts in
            EgressSystemProxyResolver.resolveRoute(
                host: host,
                port: port,
                policy: policy,
                localEgressPorts: localPorts
            )
        }
        self.dnsResolver = dnsResolver ?? { host, port in
            await Task.detached(priority: .userInitiated) {
                EgressSystemProxyResolver.resolveValidatedPublicIPs(host: host, port: port)
            }.value
        }
        if let dialer {
            self.dialer = dialer
        } else {
            let queue = networkQueue
            self.dialer = { plan in
                try await EgressLiveDialer.dial(plan, queue: queue)
            }
        }
    }

    public func updatePolicy(
        _ newPolicy: EgressGatewayPolicy,
        selfRelayHosts: Set<String>? = nil,
        localEgressPorts: Set<UInt16>? = nil
    ) async {
        policy = newPolicy
        if let selfRelayHosts {
            self.selfRelayHosts = selfRelayHosts
        }
        if let localEgressPorts {
            self.localEgressPorts = localEgressPorts
        }
        await invalidateDisallowedPendingDials()
    }

    public func updateRuntimeContext(selfRelayHosts: Set<String>, localEgressPorts: Set<UInt16>) async {
        self.selfRelayHosts = selfRelayHosts
        self.localEgressPorts = localEgressPorts
        await invalidateDisallowedPendingDials()
    }

    /// Registers or refreshes a viewer's active egress transport epoch (idempotent on repeated hello).
    /// Returns the non-blocking inbound channel used by `HostTerminalConnection` / `ConnectedViewer`.
    @discardableResult
    public func attachViewer(
        viewerID: String,
        epoch: UUID,
        authorized: Bool,
        maxChunkBytes: Int = EgressLimits.defaultChunkBytes,
        publishPolicy: Bool = true,
        send: @escaping SendClosure
    ) async -> EgressInboundChannel<EgressTunnelMessage> {
        if let existing = sessions[viewerID], existing.epoch == epoch {
            existing.maxChunkBytes = maxChunkBytes
            existing.send = send
            if existing.isProtocolFailed {
                // Keep fail-closed on this epoch until a fresh Relay epoch connects (Review #8).
                if publishPolicy {
                    await publishPolicyUpdateImmediatelyOrEnqueue(in: existing, authorized: false)
                }
                return existing.inboundChannel
            }
            let wasAuthorized = existing.isAuthorized
            existing.isAuthorized = authorized
            if wasAuthorized, !authorized {
                await teardownStreamsAndDials(in: existing, reason: .revoked, notifyPeer: true)
            }
            if publishPolicy {
                await publishPolicyUpdateImmediatelyOrEnqueue(in: existing, authorized: authorized)
            }
            return existing.inboundChannel
        }

        if let previous = sessions.removeValue(forKey: viewerID) {
            await teardownSession(previous, reason: .disconnected, notifyPeer: false)
        }

        let session = ViewerSession(
            viewerID: viewerID,
            epoch: epoch,
            isAuthorized: authorized,
            maxChunkBytes: maxChunkBytes,
            limits: flowLimits,
            send: send
        )
        _ = await session.flow.reset(newEpoch: epoch)
        sessions[viewerID] = session
        startConsumer(for: session)
        if publishPolicy {
            await publishPolicyUpdateImmediatelyOrEnqueue(in: session, authorized: authorized)
        }
        return session.inboundChannel
    }

    /// Publishes the current `policyUpdate` for an attached viewer session.
    public func publishPolicyUpdate(viewerID: String) async {
        guard let session = sessions[viewerID] else { return }
        await publishPolicyUpdateImmediatelyOrEnqueue(in: session, authorized: session.isAuthorized)
    }

    /// Updates a viewer's authorization live without disconnecting the pairing.
    /// Revocation immediately cancels all pending dials and active TCP streams.
    public func setViewerAuthorization(viewerID: String, authorized: Bool) async {
        guard let session = sessions[viewerID] else { return }
        if session.isProtocolFailed {
            // A protocol-failed session's inbound channel is permanently closed until a
            // new Relay epoch attaches; never re-authorize it on the same epoch (Review #8).
            return
        }
        let wasAuthorized = session.isAuthorized
        session.isAuthorized = authorized
        session.pendingPolicyUpdate = authorized
        if wasAuthorized, !authorized {
            await teardownStreamsAndDials(in: session, reason: .revoked, notifyPeer: true)
        }
        startControlFlushIfNeeded(for: session)
    }

    /// Non-blocking enqueue called from `HostTerminalConnection.receive()` or `ConnectedViewer`.
    /// If the bounded inbound queue overflows (peer violated credit window), fails closed immediately.
    public func enqueueInbound(viewerID: String, epoch: UUID, message: EgressTunnelMessage) {
        guard let session = sessions[viewerID], session.epoch == epoch, !session.isProtocolFailed else { return }
        if !session.inboundChannel.enqueue(message) {
            logger.warning("Egress inbound queue overflow for viewer \(viewerID); failing closed")
            Task { [weak self] in
                await self?.resetViewer(viewerID: viewerID, expectedEpoch: epoch, reason: .protocolError)
            }
        }
    }

    /// Immediately tears down all pending dials and active streams for a viewer.
    ///
    /// For `.protocolError` (inbound queue overflow on a still-live Relay epoch), keeps the
    /// session attached in fail-closed state (`isAuthorized = false`, `isProtocolFailed = true`)
    /// so `controlFlushTask` reliably delivers `.policyUpdate(authorized: false)` and
    /// `.close(.protocolError)` with no retry-count cliff until delivered or the Relay epoch resets (Review #8).
    public func resetViewer(
        viewerID: String,
        expectedEpoch: UUID? = nil,
        reason: EgressCloseReason = .disconnected
    ) async {
        guard let session = sessions[viewerID] else { return }
        if let expectedEpoch, session.epoch != expectedEpoch {
            return
        }
        if reason == .protocolError {
            guard !session.isProtocolFailed else { return }
            session.isProtocolFailed = true
            session.isAuthorized = false
            session.inboundChannel.finish()
            session.consumerTask?.cancel()
            session.consumerTask = nil
            session.pendingPolicyUpdate = false
            await teardownStreamsAndDials(in: session, reason: .protocolError, notifyPeer: true)
            startControlFlushIfNeeded(for: session)
            return
        }
        sessions.removeValue(forKey: viewerID)
        await teardownSession(session, reason: reason, notifyPeer: false)
    }

    public func shutdownAll() async {
        let allSessions = sessions
        sessions.removeAll()
        for (_, session) in allSessions {
            await teardownSession(session, reason: .disconnected, notifyPeer: false)
        }
    }

    public func diagnostics(for viewerID: String) async -> ViewerDiagnostics? {
        guard let session = sessions[viewerID] else { return nil }
        let flowDiag = await session.flow.diagnostics
        return ViewerDiagnostics(
            activeStreams: session.activeStreams.count,
            pendingDials: session.pendingDials.count,
            drainingStreams: session.drainingStreams.count,
            isAuthorized: session.isAuthorized,
            pairUnackedPeerBytes: flowDiag.pairUnackedPeerBytes,
            pairInFlightMessages: flowDiag.pairInFlightMessages,
            totalBytesSent: flowDiag.totalBytesSent,
            totalBytesReceived: flowDiag.totalBytesReceived
        )
    }

    // MARK: - Consumer Loop

    private func startConsumer(for session: ViewerSession) {
        let viewerID = session.viewerID
        let epoch = session.epoch
        let stream = session.inboundChannel.stream
        session.consumerTask = Task { [weak self] in
            for await message in stream {
                guard !Task.isCancelled else { break }
                await self?.handleInbound(viewerID: viewerID, epoch: epoch, message: message)
            }
        }
    }

    private func handleInbound(viewerID: String, epoch: UUID, message: EgressTunnelMessage) async {
        guard let session = sessions[viewerID], session.epoch == epoch else { return }

        switch message.operation {
        case let .open(streamID, host, port, initialWindowBytes):
            await handleOpen(
                session: session,
                streamID: streamID,
                host: host,
                port: port,
                initialWindowBytes: initialWindowBytes
            )

        case let .data(streamID, payload):
            guard session.isAuthorized else {
                await closeSingleStream(session: session, streamID: streamID, reason: .revoked, notifyPeer: true)
                return
            }
            guard let active = session.activeStreams[streamID] else { return }
            if !payload.isEmpty, !active.writeChannel.enqueue(payload) {
                logger.warning("Outbound TCP write queue overflow for stream \(streamID); resetting")
                await closeSingleStream(session: session, streamID: streamID, reason: .protocolError, notifyPeer: true)
            }

        case let .windowUpdate(streamID, deltaBytes):
            guard session.isAuthorized else { return }
            await session.flow.receiveWindowUpdate(streamID: streamID, deltaBytes: deltaBytes, expectedEpoch: epoch)

        case let .close(streamID, reason):
            await closeSingleStream(session: session, streamID: streamID, reason: reason, notifyPeer: false)

        case .openAck,
             .policyUpdate:
            break
        }
    }

    private func handleOpen(
        session: ViewerSession,
        streamID: UInt32,
        host: String,
        port: UInt16,
        initialWindowBytes: Int
    ) async {
        let viewerID = session.viewerID
        let epoch = session.epoch

        guard session.isAuthorized else {
            fireOpenAck(in: session, EgressTunnelMessage(.openAck(streamID: streamID, accepted: false, initialWindowBytes: 0, rejectReason: .unauthorized)))
            return
        }

        let currentPolicy = policy
        let targetValidation = EgressDomainValidator.validateTarget(
            host: host,
            port: port,
            policy: currentPolicy,
            selfRelayHosts: selfRelayHosts
        )
        let validatedTarget: (host: String, matchedAllowlist: Bool)
        switch targetValidation {
        case let .success(val):
            validatedTarget = val
        case let .failure(reason):
            fireOpenAck(in: session, EgressTunnelMessage(.openAck(streamID: streamID, accepted: false, initialWindowBytes: 0, rejectReason: reason)))
            return
        }

        guard session.pendingDials[streamID] == nil, session.activeStreams[streamID] == nil else {
            fireOpenAck(in: session, EgressTunnelMessage(.openAck(streamID: streamID, accepted: false, initialWindowBytes: 0, rejectReason: .streamLimitExceeded)))
            return
        }

        let reserved = await session.flow.openStream(streamID, initialPeerWindow: initialWindowBytes, expectedEpoch: epoch)
        guard reserved else {
            fireOpenAck(in: session, EgressTunnelMessage(.openAck(streamID: streamID, accepted: false, initialWindowBytes: 0, rejectReason: .streamLimitExceeded)))
            return
        }

        // Re-check actor reentrancy after awaiting flow reservation.
        guard let liveSession = sessions[viewerID], liveSession.epoch == epoch, liveSession.isAuthorized else {
            await session.flow.closeStream(streamID, expectedEpoch: epoch)
            fireOpenAck(in: session, EgressTunnelMessage(.openAck(streamID: streamID, accepted: false, initialWindowBytes: 0, rejectReason: .unauthorized)))
            return
        }

        let localPorts = localEgressPorts
        let routeResolver = routeResolver
        let dnsResolver = dnsResolver
        let dialer = dialer
        let targetHost = validatedTarget.host

        // Execute route resolution, DNS check, and TCP dial off the consumer loop so
        // slow upstreams or DNS lookups never stall other streams or keyboard input.
        let dialTask = Task { [weak self] in
            let route = await routeResolver(targetHost, port, currentPolicy, localPorts)
            if Task.isCancelled {
                return
            }

            let dialPlan: EgressDialPlan
            switch route {
            case let .rejected(reason):
                await self?.finishDialFailure(viewerID: viewerID, epoch: epoch, streamID: streamID, reason: reason)
                return

            case let .upstreamProxy(endpoint):
                guard let self else { return }
                // Re-validate against LIVE policy/trust after route resolution (Review #2).
                if
                    let failure = await self.recordAndValidatePendingDial(
                        viewerID: viewerID,
                        epoch: epoch,
                        streamID: streamID,
                        upstreamEndpoint: endpoint
                    ) {
                    await self.finishDialFailure(viewerID: viewerID, epoch: epoch, streamID: streamID, reason: failure)
                    return
                }
                switch endpoint.scheme {
                case .http:
                    dialPlan = .httpConnectUpstream(upstream: endpoint, targetHost: targetHost, targetPort: port)
                case .socks5:
                    dialPlan = .socks5Upstream(upstream: endpoint, targetHost: targetHost, targetPort: port)
                }

            case .direct:
                guard let self else { return }
                if
                    let failure = await self.recordAndValidatePendingDial(
                        viewerID: viewerID,
                        epoch: epoch,
                        streamID: streamID,
                        upstreamEndpoint: nil
                    ) {
                    await self.finishDialFailure(viewerID: viewerID, epoch: epoch, streamID: streamID, reason: failure)
                    return
                }
                switch await dnsResolver(targetHost, port) {
                case let .failure(reason):
                    await self.finishDialFailure(viewerID: viewerID, epoch: epoch, streamID: streamID, reason: reason)
                    return
                case let .success(ips):
                    guard let firstIP = ips.first else {
                        await self.finishDialFailure(viewerID: viewerID, epoch: epoch, streamID: streamID, reason: .dialFailed)
                        return
                    }
                    dialPlan = .directPinnedIP(ip: firstIP, port: port)
                }
            }

            if Task.isCancelled {
                return
            }

            do {
                let transport = try await dialer(dialPlan)
                if Task.isCancelled {
                    await transport.close()
                    return
                }
                await self?.finishDialSuccess(viewerID: viewerID, epoch: epoch, streamID: streamID, transport: transport)
            } catch {
                await self?.finishDialFailure(viewerID: viewerID, epoch: epoch, streamID: streamID, reason: .dialFailed)
            }
        }
        liveSession.pendingDials[streamID] = PendingDial(
            host: targetHost,
            port: port,
            initialUpstreamMode: currentPolicy.upstreamMode,
            routeResolved: false,
            upstreamEndpoint: nil,
            task: dialTask
        )
    }

    private func validateLivePolicy(
        host: String,
        port: UInt16,
        initialUpstreamMode: EgressUpstreamMode,
        routeResolved: Bool,
        upstreamEndpoint: EgressUpstreamEndpoint?
    ) -> EgressRejectReason? {
        let validation = EgressDomainValidator.validateTarget(
            host: host,
            port: port,
            policy: policy,
            selfRelayHosts: selfRelayHosts
        )
        let matchedAllowlist: Bool
        switch validation {
        case let .success(val):
            matchedAllowlist = val.matchedAllowlist
        case let .failure(reason):
            return reason
        }

        // Any change in upstream routing mode (e.g. `.direct` -> `.automatic`) invalidates
        // in-flight dials started under the old mode so stale route decisions are never used (Review #2).
        if initialUpstreamMode != policy.upstreamMode {
            return .dialFailed
        }

        guard routeResolved else {
            return nil
        }

        if let endpoint = upstreamEndpoint {
            if EgressSystemProxyResolver.isSelfEgressLoop(endpoint: endpoint, localEgressPorts: localEgressPorts) {
                return .loopBlocked
            }
            if policy.upstreamMode == .explicitProxy, policy.parsedExplicitUpstream != endpoint {
                return .dialFailed
            }
            if !matchedAllowlist, policy.trustedUpstreamFingerprint != endpoint.fingerprint {
                return .upstreamUntrusted
            }
        }
        return nil
    }

    private func recordAndValidatePendingDial(
        viewerID: String,
        epoch: UUID,
        streamID: UInt32,
        upstreamEndpoint: EgressUpstreamEndpoint?
    ) -> EgressRejectReason? {
        guard let session = sessions[viewerID], session.epoch == epoch, session.isAuthorized else {
            return .unauthorized
        }
        guard var pending = session.pendingDials[streamID] else {
            return .dialFailed
        }
        pending.routeResolved = true
        pending.upstreamEndpoint = upstreamEndpoint
        session.pendingDials[streamID] = pending
        return validateLivePolicy(
            host: pending.host,
            port: pending.port,
            initialUpstreamMode: pending.initialUpstreamMode,
            routeResolved: true,
            upstreamEndpoint: upstreamEndpoint
        )
    }

    private func invalidateDisallowedPendingDials() async {
        for session in sessions.values {
            let entries = Array(session.pendingDials)
            for (streamID, pending) in entries {
                if
                    let failure = validateLivePolicy(
                        host: pending.host,
                        port: pending.port,
                        initialUpstreamMode: pending.initialUpstreamMode,
                        routeResolved: pending.routeResolved,
                        upstreamEndpoint: pending.upstreamEndpoint
                    ) {
                    session.pendingDials.removeValue(forKey: streamID)
                    pending.task.cancel()
                    await session.flow.closeStream(streamID, expectedEpoch: session.epoch)
                    fireOpenAck(
                        in: session,
                        EgressTunnelMessage(.openAck(streamID: streamID, accepted: false, initialWindowBytes: 0, rejectReason: failure))
                    )
                }
            }
        }
    }

    private func finishDialFailure(
        viewerID: String,
        epoch: UUID,
        streamID: UInt32,
        reason: EgressRejectReason
    ) async {
        guard let session = sessions[viewerID], session.epoch == epoch else { return }
        guard session.pendingDials.removeValue(forKey: streamID) != nil else { return }
        await session.flow.closeStream(streamID, expectedEpoch: epoch)
        fireOpenAck(
            in: session,
            EgressTunnelMessage(.openAck(streamID: streamID, accepted: false, initialWindowBytes: 0, rejectReason: reason))
        )
    }

    private func finishDialSuccess(
        viewerID: String,
        epoch: UUID,
        streamID: UInt32,
        transport: any EgressOutboundStream
    ) async {
        // Post-dial revocation, epoch & live policy fence (Review P0 & #2): if revoked,
        // disconnected, or policy/trust tightened while dialing, immediately close the
        // socket and never send `openAck(accepted: true)`.
        guard
            let session = sessions[viewerID],
            session.epoch == epoch,
            session.isAuthorized,
            let pending = session.pendingDials.removeValue(forKey: streamID)
        else {
            await transport.close()
            return
        }

        if
            let failure = validateLivePolicy(
                host: pending.host,
                port: pending.port,
                initialUpstreamMode: pending.initialUpstreamMode,
                routeResolved: pending.routeResolved,
                upstreamEndpoint: pending.upstreamEndpoint
            ) {
            await transport.close()
            await session.flow.closeStream(streamID, expectedEpoch: epoch)
            fireOpenAck(
                in: session,
                EgressTunnelMessage(.openAck(streamID: streamID, accepted: false, initialWindowBytes: 0, rejectReason: failure))
            )
            return
        }

        let send = session.send
        let flow = session.flow
        let maxChunkBytes = session.maxChunkBytes

        // Install the write path BEFORE sending `openAck` so an eager peer's
        // first `data` frame (e.g. TLS ClientHello) can never arrive before
        // `activeStreams[streamID]` exists.
        let writeChannel = EgressInboundChannel<Data>(capacity: EgressLimits.maxStreamWriteQueuedMessages)
        let idleFlush = IdleFlushBox()
        let writeTask = Task { [weak self] in
            defer { idleFlush.cancel() }
            for await chunk in writeChannel.stream {
                guard !Task.isCancelled else { break }
                do {
                    try await transport.write(chunk)
                    if let delta = await flow.recordLocalWriteCompleted(streamID: streamID, bytes: chunk.count, expectedEpoch: epoch) {
                        idleFlush.cancel()
                        let delivered = await Self.sendWindowUpdateWithRetry(streamID: streamID, delta: delta, epoch: epoch, send: send)
                        if !delivered {
                            await self?.closeSingleStreamIfCurrent(viewerID: viewerID, epoch: epoch, streamID: streamID, reason: .reset, notifyPeer: true)
                            return
                        }
                    } else {
                        idleFlush.armIfNeeded {
                            Task { [weak self] in
                                try? await Task.sleep(for: .milliseconds(Self.idleWindowFlushDelayMilliseconds))
                                idleFlush.clear()
                                guard !Task.isCancelled else { return }
                                if let delta = await flow.flushLocalConsumedBytes(streamID: streamID, expectedEpoch: epoch) {
                                    await self?.enqueueIdleWindowUpdateIfCurrent(
                                        viewerID: viewerID,
                                        epoch: epoch,
                                        streamID: streamID,
                                        delta: delta
                                    )
                                }
                            }
                        }
                    }
                } catch {
                    await self?.closeSingleStreamIfCurrent(viewerID: viewerID, epoch: epoch, streamID: streamID, reason: .reset, notifyPeer: true)
                    return
                }
            }
        }
        let placeholderRead = Task<Void, Never> { }
        session.activeStreams[streamID] = ActiveStream(
            streamID: streamID,
            transport: transport,
            readTask: placeholderRead,
            writeChannel: writeChannel,
            writeTask: writeTask,
            idleFlush: idleFlush
        )
        // Observe continuous TCP failures (e.g. OS keepalive timeout while parked in
        // `waitForReadWindow` with no active I/O) so dead streams release credits (Review #2).
        transport.setOnFailure { [weak self] in
            Task {
                await self?.closeSingleStreamIfCurrent(
                    viewerID: viewerID,
                    epoch: epoch,
                    streamID: streamID,
                    reason: .reset,
                    notifyPeer: true
                )
            }
        }

        let initialWindow = await flow.limits.defaultStreamWindowBytes
        let openAckGate = session.openAckGate
        let ackSent = await openAckGate.withPermit { [weak self] in
            guard
                let self,
                await self.isActiveAuthorizedStream(viewerID: viewerID, epoch: epoch, streamID: streamID)
            else {
                return false
            }
            return await send(
                EgressTunnelMessage(.openAck(
                    streamID: streamID,
                    accepted: true,
                    initialWindowBytes: initialWindow,
                    rejectReason: nil
                )),
                epoch
            )
        } ?? false
        guard
            ackSent,
            let liveSession = sessions[viewerID],
            liveSession.epoch == epoch,
            liveSession.isAuthorized,
            liveSession.activeStreams[streamID] != nil
        else {
            if let liveSession = sessions[viewerID], liveSession.epoch == epoch {
                await closeSingleStream(session: liveSession, streamID: streamID, reason: .reset, notifyPeer: false)
            } else {
                transport.setOnFailure(nil)
                idleFlush.cancel()
                writeChannel.finish()
                writeTask.cancel()
                await transport.close()
                await flow.closeStream(streamID, expectedEpoch: epoch)
            }
            return
        }

        let readTask = Task { [weak self] in
            while !Task.isCancelled {
                // Wait for peer/pair capacity WITHOUT reserving budget while idle (Review #4).
                let readLimit = await flow.waitForReadWindow(streamID: streamID, maxBytes: maxChunkBytes, expectedEpoch: epoch)
                guard readLimit > 0, !Task.isCancelled else { break }
                do {
                    let result = try await transport.read(maxBytes: readLimit)
                    if !result.data.isEmpty {
                        var offset = 0
                        while offset < result.data.count, !Task.isCancelled {
                            let remaining = result.data.count - offset
                            let granted = await flow.acquireSendPermit(streamID: streamID, maxBytes: remaining, expectedEpoch: epoch)
                            guard granted > 0, !Task.isCancelled else { return }
                            let slice = if offset == 0, granted == result.data.count {
                                result.data
                            } else {
                                result.data.subdata(in: offset..<(offset + granted))
                            }
                            offset += slice.count
                            let sent = await send(EgressTunnelMessage(.data(streamID: streamID, payload: slice)), epoch)
                            await flow.didCompleteForwarding(streamID: streamID, bytes: slice.count, succeeded: sent, expectedEpoch: epoch)
                            guard sent else {
                                // Notify peer on live-Relay send rejection so remote does not leak stream (Review #8).
                                await self?.closeSingleStreamIfCurrent(viewerID: viewerID, epoch: epoch, streamID: streamID, reason: .reset, notifyPeer: true)
                                return
                            }
                        }
                    }
                    if result.isEOF {
                        await self?.closeSingleStreamIfCurrent(viewerID: viewerID, epoch: epoch, streamID: streamID, reason: .eof, notifyPeer: true)
                        return
                    }
                } catch is CancellationError {
                    return
                } catch EgressConnectionError.cancelled {
                    return
                } catch {
                    await self?.closeSingleStreamIfCurrent(viewerID: viewerID, epoch: epoch, streamID: streamID, reason: .reset, notifyPeer: true)
                    return
                }
            }
        }

        liveSession.activeStreams[streamID] = ActiveStream(
            streamID: streamID,
            transport: transport,
            readTask: readTask,
            writeChannel: writeChannel,
            writeTask: writeTask,
            idleFlush: idleFlush
        )
    }

    private static func sendWindowUpdateWithRetry(
        streamID: UInt32,
        delta: Int,
        epoch: UUID,
        send: SendClosure
    ) async -> Bool {
        let message = EgressTunnelMessage(.windowUpdate(streamID: streamID, deltaBytes: delta))
        if await send(message, epoch) {
            return true
        }
        try? await Task.sleep(for: .milliseconds(20))
        guard !Task.isCancelled else { return false }
        return await send(message, epoch)
    }

    private func closeSingleStreamIfCurrent(
        viewerID: String,
        epoch: UUID,
        streamID: UInt32,
        reason: EgressCloseReason,
        notifyPeer: Bool
    ) async {
        guard let session = sessions[viewerID], session.epoch == epoch else { return }
        await closeSingleStream(session: session, streamID: streamID, reason: reason, notifyPeer: notifyPeer)
    }

    private func closeSingleStream(
        session: ViewerSession,
        streamID: UInt32,
        reason: EgressCloseReason,
        notifyPeer: Bool
    ) async {
        let viewerID = session.viewerID
        let epoch = session.epoch
        let hadDial = session.pendingDials.removeValue(forKey: streamID)
        hadDial?.task.cancel()
        let active = session.activeStreams.removeValue(forKey: streamID)
        session.pendingWindowUpdates.removeValue(forKey: streamID)
        let allowGracefulDrain = reason == .eof && session.isAuthorized && sessions[viewerID]?.epoch == epoch

        // Atomically transition `active` into `drainingStreams` (or cancel abortively)
        // in the same synchronous actor turn BEFORE awaiting `flow.closeStream`, so a
        // concurrent revocation/disconnect/epoch replacement can never miss this socket (Review #3).
        if let active {
            active.transport.setOnFailure(nil)
            active.readTask.cancel()
            active.idleFlush.cancel()
            active.writeChannel.finish()
            if allowGracefulDrain {
                let drainID = UUID()
                let drainTask = Task { [weak self] in
                    let timeoutTask = Task {
                        try? await Task.sleep(for: .seconds(Self.gracefulDrainTimeoutSeconds))
                        active.writeTask.cancel()
                    }
                    await active.writeTask.value
                    timeoutTask.cancel()
                    if !Task.isCancelled {
                        await active.transport.finishWriting()
                    }
                    await active.transport.close()
                    await self?.finishDrainingStream(viewerID: viewerID, epoch: epoch, drainID: drainID)
                }
                session.drainingStreams[drainID] = DrainingStream(
                    task: drainTask,
                    abort: {
                        active.writeTask.cancel()
                        await active.transport.close()
                    }
                )
            } else {
                active.writeTask.cancel()
            }
        }

        await session.flow.closeStream(streamID, expectedEpoch: epoch)
        if let active, !allowGracefulDrain {
            await active.transport.close()
        }

        if
            notifyPeer,
            hadDial != nil || active != nil,
            let liveSession = sessions[viewerID],
            liveSession.epoch == epoch {
            enqueueCloseNotification(in: liveSession, streamID: streamID, reason: reason)
        }
    }

    private func enqueueCloseNotification(
        in session: ViewerSession,
        streamID: UInt32,
        reason: EgressCloseReason
    ) {
        session.pendingCloses[streamID] = reason
        startControlFlushIfNeeded(for: session)
    }

    private func enqueuePolicyUpdate(in session: ViewerSession, authorized: Bool) {
        session.pendingPolicyUpdate = authorized
        startControlFlushIfNeeded(for: session)
    }

    private func publishPolicyUpdateImmediatelyOrEnqueue(in session: ViewerSession, authorized: Bool) async {
        let viewerID = session.viewerID
        let epoch = session.epoch
        let delivered = await session.send(EgressTunnelMessage(.policyUpdate(authorized: authorized)), epoch)
        guard let live = sessions[viewerID], live.epoch == epoch else { return }
        if !delivered || live.isAuthorized != authorized {
            enqueuePolicyUpdate(in: live, authorized: live.isAuthorized)
        }
    }

    private func enqueueIdleWindowUpdateIfCurrent(
        viewerID: String,
        epoch: UUID,
        streamID: UInt32,
        delta: Int
    ) {
        guard delta > 0, let session = sessions[viewerID], session.epoch == epoch, session.activeStreams[streamID] != nil else {
            return
        }
        session.pendingWindowUpdates[streamID, default: 0] += delta
        startControlFlushIfNeeded(for: session)
    }

    private func startControlFlushIfNeeded(for session: ViewerSession) {
        guard session.controlFlushTask == nil else { return }
        let viewerID = session.viewerID
        let epoch = session.epoch
        let backoffs = controlRetryBackoffsMilliseconds
        let sustainedDelay = sustainedControlRetryIntervalMilliseconds
        session.controlFlushTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let self else { return }
                let batch = await self.claimPendingControlBatch(
                    viewerID: viewerID,
                    epoch: epoch,
                    maxCount: EgressLimits.maxInFlightControlFlushes
                )
                guard !batch.isEmpty else { return }
                let results: [(PendingControlKey, Bool)] = await withTaskGroup(of: (PendingControlKey, Bool).self) { group in
                    for dispatch in batch {
                        group.addTask {
                            let delivered = await dispatch.send(dispatch.message, epoch)
                            return (dispatch.key, delivered)
                        }
                    }
                    var collected: [(PendingControlKey, Bool)] = []
                    collected.reserveCapacity(batch.count)
                    for await result in group {
                        collected.append(result)
                    }
                    return collected
                }
                let allDelivered = results.allSatisfy(\.1)
                let anyDelivered = results.contains { $0.1 }
                await self.completeControlBatch(viewerID: viewerID, epoch: epoch, results: results)
                if allDelivered {
                    attempt = 0
                    continue
                }
                if anyDelivered {
                    attempt = 0
                }
                // Relay queue saturated: keep retrying control delivery while this epoch stays
                // live without tearing down unrelated healthy streams (Review #8).
                let delayMs = attempt < backoffs.count ? backoffs[attempt] : sustainedDelay
                attempt += 1
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
        }
    }

    private func claimPendingControlBatch(
        viewerID: String,
        epoch: UUID,
        maxCount: Int
    ) -> [PendingControlDispatch] {
        guard let session = sessions[viewerID], session.epoch == epoch else { return [] }
        let budget = max(1, maxCount)
        var batch: [PendingControlDispatch] = []
        batch.reserveCapacity(budget)
        var claimedStreams = Set<UInt32>()

        // Policy updates take top priority (at most one in flight at a time).
        if let authorized = session.pendingPolicyUpdate {
            batch.append(PendingControlDispatch(
                key: .policyUpdate(authorized),
                message: EgressTunnelMessage(.policyUpdate(authorized: authorized)),
                send: session.send
            ))
        }

        // Prune stale window updates for closed streams before scheduling.
        for streamID in Array(session.pendingWindowUpdates.keys) {
            if session.activeStreams[streamID] == nil || session.pendingCloses[streamID] != nil || (session.pendingWindowUpdates[streamID] ?? 0) <= 0 {
                session.pendingWindowUpdates.removeValue(forKey: streamID)
            }
        }

        // Reserve a fair slice for healthy streams' idle window updates during bulk closes,
        // using round-robin cursors so active low-numbered streams never starve higher IDs (Review #3②).
        let orderedWindowIDs = EgressControlScheduler.roundRobinStreamIDs(
            session.pendingWindowUpdates.keys,
            after: session.lastWindowControlStreamID
        )
        let orderedCloseIDs = EgressControlScheduler.roundRobinStreamIDs(
            session.pendingCloses.keys,
            after: session.lastCloseControlStreamID
        )
        let reservedWindowCount = orderedCloseIDs.isEmpty ? budget : min(orderedWindowIDs.count, max(1, budget / 4))

        for streamID in orderedWindowIDs.prefix(reservedWindowCount) where batch.count < budget {
            guard let delta = session.pendingWindowUpdates[streamID], delta > 0 else { continue }
            claimedStreams.insert(streamID)
            session.lastWindowControlStreamID = streamID
            batch.append(PendingControlDispatch(
                key: .windowUpdate(streamID, delta),
                message: EgressTunnelMessage(.windowUpdate(streamID: streamID, deltaBytes: delta)),
                send: session.send
            ))
        }

        for streamID in orderedCloseIDs where batch.count < budget {
            guard let reason = session.pendingCloses[streamID], claimedStreams.insert(streamID).inserted else { continue }
            session.lastCloseControlStreamID = streamID
            batch.append(PendingControlDispatch(
                key: .close(streamID, reason),
                message: EgressTunnelMessage(.close(streamID: streamID, reason: reason)),
                send: session.send
            ))
        }

        for streamID in orderedWindowIDs.dropFirst(reservedWindowCount) where batch.count < budget {
            guard let delta = session.pendingWindowUpdates[streamID], delta > 0, claimedStreams.insert(streamID).inserted else { continue }
            session.lastWindowControlStreamID = streamID
            batch.append(PendingControlDispatch(
                key: .windowUpdate(streamID, delta),
                message: EgressTunnelMessage(.windowUpdate(streamID: streamID, deltaBytes: delta)),
                send: session.send
            ))
        }

        if batch.isEmpty {
            session.controlFlushTask = nil
        }
        return batch
    }

    private func completeControlBatch(
        viewerID: String,
        epoch: UUID,
        results: [(PendingControlKey, Bool)]
    ) {
        guard let session = sessions[viewerID], session.epoch == epoch else { return }
        for (key, delivered) in results where delivered {
            switch key {
            case let .policyUpdate(sentAuthorized):
                if session.pendingPolicyUpdate == sentAuthorized {
                    session.pendingPolicyUpdate = nil
                }
            case let .close(streamID, sentReason):
                if session.pendingCloses[streamID] == sentReason {
                    session.pendingCloses.removeValue(forKey: streamID)
                }
            case let .windowUpdate(streamID, sentDelta):
                if let remaining = session.pendingWindowUpdates[streamID] {
                    let updated = remaining - sentDelta
                    if updated > 0 {
                        session.pendingWindowUpdates[streamID] = updated
                    } else {
                        session.pendingWindowUpdates.removeValue(forKey: streamID)
                    }
                }
            }
        }
    }

    private func finishDrainingStream(viewerID: String, epoch: UUID, drainID: UUID) {
        guard let session = sessions[viewerID], session.epoch == epoch else { return }
        session.drainingStreams.removeValue(forKey: drainID)
    }

    private func teardownStreamsAndDials(
        in session: ViewerSession,
        reason: EgressCloseReason,
        notifyPeer: Bool
    ) async {
        // Atomically snapshot and clear ALL stream collections BEFORE the first `await`,
        // so actor reentrancy during async `abort()`/`close()`/`flow.reset()` can never
        // move another active stream into `drainingStreams` behind teardown's back (Review #3).
        let dials = session.pendingDials
        session.pendingDials.removeAll()
        let draining = session.drainingStreams
        session.drainingStreams.removeAll()
        let streams = session.activeStreams
        session.activeStreams.removeAll()
        session.pendingWindowUpdates.removeAll()

        for (_, pending) in dials {
            pending.task.cancel()
        }
        for (_, entry) in draining {
            entry.task.cancel()
        }
        for (_, active) in streams {
            active.transport.setOnFailure(nil)
            active.readTask.cancel()
            active.idleFlush.cancel()
            active.writeChannel.finish()
            active.writeTask.cancel()
        }

        if notifyPeer {
            for streamID in streams.keys {
                session.pendingCloses[streamID] = reason
            }
            for streamID in dials.keys {
                session.pendingCloses[streamID] = reason
            }
            if !session.pendingCloses.isEmpty {
                startControlFlushIfNeeded(for: session)
            }
        }

        let flow = session.flow
        let resetEpoch = session.epoch
        await withTaskGroup(of: Void.self) { group in
            for (_, entry) in draining {
                group.addTask { await entry.abort() }
            }
            for (_, active) in streams {
                group.addTask { await active.transport.close() }
            }
            group.addTask { _ = await flow.reset(newEpoch: resetEpoch) }
        }
    }

    private func teardownSession(
        _ session: ViewerSession,
        reason: EgressCloseReason,
        notifyPeer: Bool
    ) async {
        session.inboundChannel.finish()
        session.consumerTask?.cancel()
        session.consumerTask = nil
        session.controlFlushTask?.cancel()
        session.controlFlushTask = nil
        session.pendingCloses.removeAll()
        session.pendingWindowUpdates.removeAll()
        session.lastWindowControlStreamID = 0
        session.lastCloseControlStreamID = 0
        session.pendingPolicyUpdate = nil
        await teardownStreamsAndDials(
            in: session,
            reason: reason,
            notifyPeer: notifyPeer
        )
    }

    private func isActiveAuthorizedStream(viewerID: String, epoch: UUID, streamID: UInt32) -> Bool {
        guard
            let live = sessions[viewerID],
            live.epoch == epoch,
            live.isAuthorized,
            live.activeStreams[streamID] != nil
        else {
            return false
        }
        return true
    }

    private func isSessionEpochCurrent(viewerID: String, epoch: UUID) -> Bool {
        sessions[viewerID]?.epoch == epoch
    }

    private func fireOpenAck(in session: ViewerSession, _ message: EgressTunnelMessage) {
        let viewerID = session.viewerID
        let send = session.send
        let epoch = session.epoch
        let gate = session.openAckGate
        Task { [weak self] in
            _ = await gate.withPermit {
                guard let self, await self.isSessionEpochCurrent(viewerID: viewerID, epoch: epoch) else {
                    return false
                }
                return await send(message, epoch)
            }
        }
    }
}
