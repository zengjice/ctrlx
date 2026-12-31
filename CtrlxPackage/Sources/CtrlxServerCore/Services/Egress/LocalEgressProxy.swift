import CtrlxCore
import CtrlxNetworking
import Foundation
import Logging
import Network

/// Parsed HTTP/1.1 `CONNECT` proxy handshake.
public enum EgressHTTPConnectParseResult: Sendable, Equatable {
    case connect(host: String, port: UInt16)
    case methodNotAllowed
    case proxyAuthRequired
    case badRequest
}

/// Pure, unit-testable HTTP/1.1 `CONNECT` header parser with constant-time Basic auth check.
public enum EgressHTTPConnectParser {
    public static func parse(
        headerBytes: Data,
        expectedUsername: String,
        expectedPassword: String
    ) -> EgressHTTPConnectParseResult {
        // swiftlint:disable:next optional_data_string_conversion - Other headers may contain non-UTF-8 bytes.
        let text = String(decoding: headerBytes, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .badRequest
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 3 else {
            return .badRequest
        }
        let method = parts[0].uppercased()
        guard method == "CONNECT" else {
            return .methodNotAllowed
        }
        guard parts[2].uppercased().hasPrefix("HTTP/1.") else {
            return .badRequest
        }

        // Authenticate before parsing/reflecting target details.
        var authHeaderValue: String?
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "proxy-authorization" {
                authHeaderValue = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                break
            }
        }
        guard verifyBasicAuth(authHeaderValue, username: expectedUsername, password: expectedPassword) else {
            return .proxyAuthRequired
        }

        let authority = String(parts[1])
        guard let (host, port) = parseAuthority(authority) else {
            return .badRequest
        }
        return .connect(host: host, port: port)
    }

    public static func verifyBasicAuth(
        _ headerValue: String?,
        username: String,
        password: String
    ) -> Bool {
        guard let headerValue else { return false }
        let parts = headerValue.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "basic" else {
            return false
        }
        let token = String(parts[1]).trimmingCharacters(in: .whitespaces)
        guard let decoded = Data(base64Encoded: token) else {
            return false
        }
        let expected = Data("\(username):\(password)".utf8)
        return EgressSecurityHelpers.constantTimeEqual(decoded, expected)
    }

    public static func parseAuthority(_ authority: String) -> (host: String, port: UInt16)? {
        guard !authority.isEmpty, !authority.contains("/"), !authority.contains("@") else {
            return nil
        }
        if authority.hasPrefix("[") {
            guard let closeBracket = authority.firstIndex(of: "]") else { return nil }
            let host = String(authority[...closeBracket])
            let remainder = authority[authority.index(after: closeBracket)...]
            guard remainder.hasPrefix(":"), let port = UInt16(remainder.dropFirst()), port > 0 else {
                return nil
            }
            return (host, port)
        }
        guard let colon = authority.lastIndex(of: ":") else { return nil }
        let host = String(authority[..<colon])
        let portString = String(authority[authority.index(after: colon)...])
        guard !host.isEmpty, let port = UInt16(portString), port > 0 else {
            return nil
        }
        return (host, port)
    }
}

/// Epoch-scoped monotonic stream-ID allocator & detached-close drain coordinator shared
/// across local proxy listener restarts (port changes, token rotation, disable/re-enable)
/// on the same Relay connection epoch so newly started listeners:
/// 1. never collide with in-flight remote stream IDs (Review #5);
/// 2. wait for draining remote slots instead of racing ahead of detached `.close` flushes
///    and triggering `.streamLimitExceeded` on Host A (Review #3①).
final public class EgressStreamIDSequence: @unchecked Sendable {
    final package class DrainWaiter: @unchecked Sendable {
        package let id = UUID()
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var resumed = false

        package func install(_ continuation: CheckedContinuation<Void, Never>) {
            let immediate: Bool = lock.withLock {
                if resumed {
                    return true
                }
                self.continuation = continuation
                return false
            }
            if immediate {
                continuation.resume()
            }
        }

        package func resumeOnce() {
            let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                guard !resumed else { return nil }
                resumed = true
                let existing = continuation
                continuation = nil
                return existing
            }
            cont?.resume()
        }

        package func wait() async {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled {
                        install(continuation)
                        resumeOnce()
                        return
                    }
                    install(continuation)
                }
            } onCancel: {
                resumeOnce()
            }
        }
    }

    private let lock = NSLock()
    private var activeEpoch: UUID?
    private var nextID: UInt32 = 1
    private var pendingDetachedClosesByEpoch: [UUID: Set<UInt32>] = [:]
    private var waitersByEpoch: [UUID: [UUID: DrainWaiter]] = [:]

    public init() { }

    public func next(for epoch: UUID) -> UInt32 {
        lock.withLock {
            if activeEpoch != epoch {
                activeEpoch = epoch
                nextID = 1
            }
            let id = nextID
            nextID &+= 1
            if nextID == 0 {
                nextID = 1
            }
            return id
        }
    }

    package func registerDetachedCloses<S: Sequence>(_ streamIDs: S, for epoch: UUID) where S.Element == UInt32 {
        lock.withLock {
            var set = pendingDetachedClosesByEpoch[epoch] ?? []
            for id in streamIDs {
                set.insert(id)
            }
            if !set.isEmpty {
                pendingDetachedClosesByEpoch[epoch] = set
            }
        }
    }

    package func markDetachedCloseCompleted(_ streamID: UInt32, for epoch: UUID) {
        let toWake: [DrainWaiter] = lock.withLock {
            guard var set = pendingDetachedClosesByEpoch[epoch] else { return [] }
            guard set.remove(streamID) != nil else { return [] }
            if set.isEmpty {
                pendingDetachedClosesByEpoch.removeValue(forKey: epoch)
            } else {
                pendingDetachedClosesByEpoch[epoch] = set
            }
            return Array(waitersByEpoch.removeValue(forKey: epoch)?.values ?? [:].values)
        }
        for waiter in toWake {
            waiter.resumeOnce()
        }
    }

    package func clearDetachedCloses(for epoch: UUID) {
        let toWake: [DrainWaiter] = lock.withLock {
            pendingDetachedClosesByEpoch.removeValue(forKey: epoch)
            return Array(waitersByEpoch.removeValue(forKey: epoch)?.values ?? [:].values)
        }
        for waiter in toWake {
            waiter.resumeOnce()
        }
    }

    public func clearOtherEpochs(keeping currentEpoch: UUID) {
        let toWake: [DrainWaiter] = lock.withLock {
            var woken: [DrainWaiter] = []
            for key in Array(pendingDetachedClosesByEpoch.keys) where key != currentEpoch {
                pendingDetachedClosesByEpoch.removeValue(forKey: key)
            }
            for key in Array(waitersByEpoch.keys) where key != currentEpoch {
                if let map = waitersByEpoch.removeValue(forKey: key) {
                    woken.append(contentsOf: map.values)
                }
            }
            return woken
        }
        for waiter in toWake {
            waiter.resumeOnce()
        }
    }

    public func pendingDetachedCloseCount(for epoch: UUID) -> Int {
        lock.withLock { pendingDetachedClosesByEpoch[epoch]?.count ?? 0 }
    }

    package func waitForDetachedCloseProgress(
        for epoch: UUID,
        observedCount: Int,
        waiter: DrainWaiter
    ) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let shouldResumeImmediately: Bool = lock.withLock {
                    let currentCount = pendingDetachedClosesByEpoch[epoch]?.count ?? 0
                    if Task.isCancelled || currentCount != observedCount {
                        return true
                    }
                    waitersByEpoch[epoch, default: [:]][waiter.id] = waiter
                    return false
                }
                waiter.install(continuation)
                if shouldResumeImmediately {
                    removeWaiter(id: waiter.id, for: epoch)
                    waiter.resumeOnce()
                }
            }
        } onCancel: {
            removeWaiter(id: waiter.id, for: epoch)
            waiter.resumeOnce()
        }
    }

    package func removeWaiter(id: UUID, for epoch: UUID) {
        lock.withLock {
            guard var map = waitersByEpoch[epoch] else { return }
            map.removeValue(forKey: id)
            if map.isEmpty {
                waitersByEpoch.removeValue(forKey: epoch)
            } else {
                waitersByEpoch[epoch] = map
            }
        }
    }
}

/// Host B localhost fixed-port dual-protocol proxy (`HTTP CONNECT` + `SOCKS5 ATYP=0x03`)
/// for a single paired remote Host.
///
/// Design invariants:
/// - Listens strictly on `127.0.0.1:<port>`.
/// - First-byte sniffing dispatches `0x05` → SOCKS5 (RFC 1928/1929) and ASCII → HTTP/1.1 `CONNECT`.
/// - Mandatory constant-time Basic / RFC-1929 authentication on every connection.
/// - Never replies success (`200` / SOCKS5 `0x00`) until remote Host A returns `openAck(accepted: true)`.
/// - Enforces local anti-loop guard against CtrlX Relay hostnames, loopback, raw IPs, and non-443 ports.
/// - Strictly Fail-Closed (`503` / SOCKS5 `0x04`) when Host A is offline, unauthorized, or transport resets.
public actor LocalEgressProxy {
    public typealias SendClosure = @Sendable (_ message: EgressTunnelMessage, _ expectedEpoch: UUID) async -> Bool
    public typealias EpochValidityClosure = @Sendable (_ expectedEpoch: UUID) async -> Bool

    public struct Diagnostics: Sendable, Equatable {
        public let boundPort: UInt16
        public let isListening: Bool
        public let isRemoteReady: Bool
        public let isAuthorized: Bool
        public let activeStreams: Int
        public let pendingOpens: Int
        public let drainingStreams: Int
        public let pairUnackedPeerBytes: Int
        public let pairInFlightMessages: Int
        public let totalBytesSent: UInt64
        public let totalBytesReceived: UInt64
    }

    private enum ClientProtocol {
        case httpConnect
        case socks5
    }

    private struct RemoteSession {
        package var epoch: UUID
        package var isAuthorized: Bool
        package var isProtocolFailed = false
        package var maxChunkBytes: Int
        package var send: SendClosure
        package var isEpochCurrent: EpochValidityClosure?
        package let openSendGate = EgressConcurrencyGate(limit: EgressLimits.maxInFlightOpenControls)
    }

    package enum TestPausePoint: Sendable {
        case beforeActivateStream(UInt32)
        case beforeHandshakeReply(UInt32)
        case afterHandshakeReply(UInt32)
        case beforeHandleClientDisconnected(UInt32)
    }

    package typealias TestPauseHook = @Sendable (TestPausePoint) async -> Void

    private struct PendingOpen {
        package let streamID: UInt32
        package let epoch: UUID
        package let continuation: CheckedContinuation<OpenResult, Never>
        package let timeoutTask: Task<Void, Never>
        package let sendTask: Task<Void, Never>
    }

    private enum OpenResult: Sendable {
        case accepted(initialWindowBytes: Int)
        case rejected(EgressRejectReason)
        case timedOut
        case disconnected
        case clientDisconnected(openSent: Bool)
    }

    private static let gracefulDrainTimeoutSeconds: TimeInterval = 5
    private static let idleWindowFlushDelayMilliseconds = 25
    private static let defaultControlRetryBackoffsMilliseconds = [20, 50, 100, 200]
    private static let defaultSustainedControlRetryIntervalMilliseconds = 250
    private static let maxUnmonitoredPostStopRetries = 120

    private enum PendingControlKey: Equatable, Sendable {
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

    private struct ActiveClientStream {
        package let streamID: UInt32
        package let epoch: UUID
        package let connection: NWConnection
        package let readTask: Task<Void, Never>
        package let writeChannel: EgressInboundChannel<Data>
        package let writeTask: Task<Void, Never>
        package let idleFlush: IdleFlushBox
    }

    private struct PreActiveStream {
        package let epoch: UUID
        package let writeChannel: EgressInboundChannel<Data>
        package var pendingRemoteClose: EgressCloseReason?
        package var writeOverflowed = false
    }

    private struct DrainingClientStream {
        package let streamID: UInt32
        package let epoch: UUID
        package let task: Task<Void, Never>
        package let abort: @Sendable () -> Void
    }

    final private class ClientTerminationLatch: @unchecked Sendable {
        private let lock = NSLock()
        private var terminated = false
        private var onWake: (@Sendable () -> Void)?

        package var isTerminated: Bool {
            lock.withLock { terminated }
        }

        package func markTerminated() {
            let wake: (@Sendable () -> Void)? = lock.withLock {
                terminated = true
                let existing = onWake
                onWake = nil
                return existing
            }
            wake?()
        }

        package func setWakeHandler(_ handler: (@Sendable () -> Void)?) {
            let alreadyTerminated: Bool = lock.withLock {
                if terminated {
                    onWake = nil
                    return true
                }
                onWake = handler
                return false
            }
            if alreadyTerminated {
                handler?()
            }
        }
    }

    final private class OpenSendTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var started = false

        package var wasStarted: Bool {
            lock.withLock { started }
        }

        package func markStarted() {
            lock.withLock { started = true }
        }
    }

    private let logger = Logger(label: "com.jicezeng.ctrlx.egress.localproxy")
    private let networkQueue = DispatchQueue(label: "com.gravtice.ctrlx.egress.localproxy", qos: .userInitiated)
    private let hostID: String
    private let requestedPort: UInt16
    private let username: String
    private let password: String
    private let flow: EgressFlowController
    private let streamIDSequence: EgressStreamIDSequence
    private let handshakeTimeoutSeconds: TimeInterval
    private let openAckTimeoutSeconds: TimeInterval
    private let controlRetryBackoffsMilliseconds: [Int]
    private let sustainedControlRetryIntervalMilliseconds: Int

    private var listener: NWListener?
    private var stopped = false
    private var stoppedEpoch: UUID?
    public private(set) var boundPort: UInt16 = 0

    private var selfRelayHosts: Set<String>
    private var remoteSession: RemoteSession?
    private var inboundChannel: EgressInboundChannel<EgressTunnelMessage>?
    private var consumerTask: Task<Void, Never>?

    private var handshakingConnections: [ObjectIdentifier: NWConnection] = [:]
    private var slotDrainWaiters: [UUID: @Sendable () -> Void] = [:]
    private var pendingOpens: [UInt32: PendingOpen] = [:]
    private var preActiveStreams: [UInt32: PreActiveStream] = [:]
    private var activeStreams: [UInt32: ActiveClientStream] = [:]
    private var drainingStreams: [UUID: DrainingClientStream] = [:]
    private var pendingCloses: [UInt32: EgressCloseReason] = [:]
    private var pendingWindowUpdates: [UInt32: Int] = [:]
    private var lastWindowControlStreamID: UInt32 = 0
    private var lastCloseControlStreamID: UInt32 = 0
    private var controlFlushTask: Task<Void, Never>?
    private var testPauseHook: TestPauseHook?

    package func setTestPauseHook(_ hook: TestPauseHook?) {
        testPauseHook = hook
    }

    public init(
        hostID: String,
        port: UInt16,
        username: String = EgressLimits.localProxyUsername,
        password: String,
        selfRelayHosts: Set<String> = [],
        flowLimits: EgressFlowLimits = .default,
        streamIDSequence: EgressStreamIDSequence = EgressStreamIDSequence(),
        handshakeTimeoutSeconds: TimeInterval = EgressLimits.clientHandshakeTimeoutSeconds,
        openAckTimeoutSeconds: TimeInterval = EgressLimits.openAckTimeoutSeconds,
        controlRetryBackoffsMilliseconds: [Int] = [20, 50, 100, 200],
        sustainedControlRetryIntervalMilliseconds: Int = 250
    ) {
        self.hostID = hostID
        self.requestedPort = port
        self.username = username
        self.password = password
        self.selfRelayHosts = selfRelayHosts
        self.flow = EgressFlowController(limits: flowLimits)
        self.streamIDSequence = streamIDSequence
        self.handshakeTimeoutSeconds = handshakeTimeoutSeconds
        self.openAckTimeoutSeconds = openAckTimeoutSeconds
        self.controlRetryBackoffsMilliseconds = controlRetryBackoffsMilliseconds.isEmpty
            ? Self.defaultControlRetryBackoffsMilliseconds
            : controlRetryBackoffsMilliseconds
        self.sustainedControlRetryIntervalMilliseconds = max(1, sustainedControlRetryIntervalMilliseconds)
    }

    public func start() async throws -> UInt16 {
        guard !stopped else {
            throw EgressConnectionError.cancelled
        }
        if let listener, boundPort > 0 {
            _ = listener
            return boundPort
        }

        let params = EgressConnectionIO.makeTCPParameters(allowLocalEndpointReuse: true)
        let nwPort: NWEndpoint.Port = requestedPort == 0
            ? .any
            : (NWEndpoint.Port(rawValue: requestedPort) ?? .any)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)

        let nwListener = try NWListener(using: params)
        listener = nwListener

        let actualPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let done = EgressOneShotFlag()
            nwListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard done.trySet() else { return }
                    if let raw = nwListener.port?.rawValue, raw > 0 {
                        continuation.resume(returning: raw)
                    } else {
                        continuation.resume(throwing: EgressConnectionError.failed("Loopback proxy bound to port 0."))
                    }
                case let .failed(error):
                    guard done.trySet() else { return }
                    nwListener.cancel()
                    continuation.resume(throwing: EgressConnectionError.failed("Port \(self.requestedPort) unavailable: \(error.localizedDescription)"))
                case let .waiting(error):
                    // A loopback-only listener has no transient interface condition to wait out;
                    // macOS surfaces port-in-use as `.waiting` on some versions.
                    guard done.trySet() else { return }
                    nwListener.cancel()
                    continuation.resume(throwing: EgressConnectionError.failed("Port \(self.requestedPort) unavailable: \(error.localizedDescription)"))
                case .cancelled:
                    guard done.trySet() else { return }
                    continuation.resume(throwing: EgressConnectionError.cancelled)
                default:
                    break
                }
            }
            nwListener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                Task { await self.acceptConnection(connection) }
            }
            nwListener.start(queue: networkQueue)
        }

        boundPort = actualPort
        return actualPort
    }

    public func stop() async {
        guard !stopped else { return }
        stopped = true
        let activeListener = listener
        listener = nil
        boundPort = 0
        activeListener?.newConnectionHandler = nil

        for (_, conn) in handshakingConnections {
            conn.cancel()
        }
        handshakingConnections.removeAll()

        // Claim all active/pending streams and launch detached `.close` delivery BEFORE
        // suspending to await `activeListener.cancel()`, eliminating the reentrancy window
        // where a concurrent `sendAll` or EOF could drop a stream without notifying Host A (Review #5 & #8).
        let stoppedSession = remoteSession
        stoppedEpoch = stoppedSession?.epoch
        await teardownRemoteWork(reason: .disconnected, notifyPeer: true)
        controlFlushTask?.cancel()
        controlFlushTask = nil
        let remainingCloses = pendingCloses
        pendingCloses.removeAll()
        pendingWindowUpdates.removeAll()
        inboundChannel?.finish()
        inboundChannel = nil
        consumerTask?.cancel()
        consumerTask = nil
        remoteSession = nil
        if let stoppedSession, !remainingCloses.isEmpty {
            launchDetachedCloseFlush(
                closes: remainingCloses,
                epoch: stoppedSession.epoch,
                send: stoppedSession.send,
                isEpochCurrent: stoppedSession.isEpochCurrent
            )
        }

        if let activeListener {
            if case .cancelled = activeListener.state {
                activeListener.stateUpdateHandler = nil
            } else {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let done = EgressOneShotFlag()
                    let timeout = Task {
                        try? await Task.sleep(for: .seconds(1))
                        guard done.trySet() else { return }
                        activeListener.stateUpdateHandler = nil
                        continuation.resume()
                    }
                    activeListener.stateUpdateHandler = { state in
                        if case .cancelled = state {
                            guard done.trySet() else { return }
                            timeout.cancel()
                            activeListener.stateUpdateHandler = nil
                            continuation.resume()
                        }
                    }
                    activeListener.cancel()
                }
            }
        }
    }

    public func updateSelfRelayHosts(_ hosts: Set<String>) {
        selfRelayHosts = hosts
    }

    /// Binds or refreshes the remote Relay transport session for this Host.
    /// Idempotent when called on the same `epoch` without revoking authorization.
    /// Returns the bounded FIFO inbound channel for non-blocking, strictly ordered delivery.
    @discardableResult
    public func attachRemoteSession(
        epoch: UUID,
        authorized: Bool,
        maxChunkBytes: Int = EgressLimits.defaultChunkBytes,
        isEpochCurrent: EpochValidityClosure? = nil,
        send: @escaping SendClosure
    ) async -> EgressInboundChannel<EgressTunnelMessage> {
        if var existing = remoteSession, existing.epoch == epoch {
            existing.maxChunkBytes = maxChunkBytes
            existing.send = send
            existing.isEpochCurrent = isEpochCurrent
            if existing.isProtocolFailed {
                // Keep fail-closed on this epoch until a fresh Relay epoch connects (Review #8).
                remoteSession = existing
                let closedChannel = EgressInboundChannel<EgressTunnelMessage>(capacity: 1)
                closedChannel.finish()
                return closedChannel
            }
            if let channel = inboundChannel {
                let wasAuthorized = existing.isAuthorized
                existing.isAuthorized = authorized
                remoteSession = existing
                if wasAuthorized, !authorized {
                    await teardownRemoteWork(reason: .revoked, notifyPeer: false)
                }
                return channel
            }
        }

        // Switching to a brand-new Relay epoch: drop previous epoch's pending controls without notifying old peer.
        streamIDSequence.clearOtherEpochs(keeping: epoch)
        controlFlushTask?.cancel()
        controlFlushTask = nil
        pendingCloses.removeAll()
        pendingWindowUpdates.removeAll()
        lastWindowControlStreamID = 0
        lastCloseControlStreamID = 0
        await teardownRemoteWork(reason: .disconnected, notifyPeer: false)
        inboundChannel?.finish()
        consumerTask?.cancel()

        _ = await flow.reset(newEpoch: epoch)
        remoteSession = RemoteSession(
            epoch: epoch,
            isAuthorized: authorized,
            maxChunkBytes: maxChunkBytes,
            send: send,
            isEpochCurrent: isEpochCurrent
        )
        let channel = EgressInboundChannel<EgressTunnelMessage>(capacity: EgressLimits.maxInboundQueuedMessages)
        inboundChannel = channel
        consumerTask = Task { [weak self] in
            for await message in channel.stream {
                guard !Task.isCancelled else { break }
                await self?.handleRemoteInbound(epoch: epoch, message: message)
            }
        }
        return channel
    }

    /// Non-blocking enqueue from `ViewerRelayClient` receive loop.
    public func enqueueRemoteInbound(epoch: UUID, message: EgressTunnelMessage) {
        guard let session = remoteSession, session.epoch == epoch, !session.isProtocolFailed, let channel = inboundChannel else { return }
        if !channel.enqueue(message) {
            logger.warning("Viewer egress inbound queue overflow for host \(hostID); failing closed on epoch")
            Task { [weak self] in
                await self?.resetForProtocolError(expectedEpoch: epoch)
            }
        }
    }

    /// Same-epoch fail-closed reset on inbound queue overflow: closes all local connections,
    /// rejects subsequent local requests with 503/0x04, and notifies Host A to release every
    /// active stream & pending open via the live control queue (Review #8).
    public func resetForProtocolError(expectedEpoch: UUID) async {
        guard !stopped, var session = remoteSession, session.epoch == expectedEpoch else { return }
        guard !session.isProtocolFailed else { return }
        session.isProtocolFailed = true
        session.isAuthorized = false
        remoteSession = session
        inboundChannel?.finish()
        inboundChannel = nil
        consumerTask?.cancel()
        consumerTask = nil
        await teardownRemoteWork(reason: .protocolError, notifyPeer: true)
    }

    /// Immediately resets all pending opens and active local connections when the Relay link drops.
    public func resetRemoteSession(newEpoch: UUID = UUID()) async {
        streamIDSequence.clearOtherEpochs(keeping: newEpoch)
        controlFlushTask?.cancel()
        controlFlushTask = nil
        pendingCloses.removeAll()
        pendingWindowUpdates.removeAll()
        lastWindowControlStreamID = 0
        lastCloseControlStreamID = 0
        await teardownRemoteWork(reason: .disconnected, notifyPeer: false)
        inboundChannel?.finish()
        inboundChannel = nil
        consumerTask?.cancel()
        consumerTask = nil
        remoteSession = nil
        _ = await flow.reset(newEpoch: newEpoch)
    }

    package func pendingDrainAdmissionCount() async -> Int {
        await flow.pendingDrainAdmissionCount
    }

    public func diagnostics() async -> Diagnostics {
        let flowDiag = await flow.diagnostics
        return Diagnostics(
            boundPort: boundPort,
            isListening: listener != nil && boundPort > 0 && !stopped,
            isRemoteReady: remoteSession != nil,
            isAuthorized: remoteSession?.isAuthorized == true,
            activeStreams: activeStreams.count,
            pendingOpens: pendingOpens.count,
            drainingStreams: drainingStreams.count,
            pairUnackedPeerBytes: flowDiag.pairUnackedPeerBytes,
            pairInFlightMessages: flowDiag.pairInFlightMessages,
            totalBytesSent: flowDiag.totalBytesSent,
            totalBytesReceived: flowDiag.totalBytesReceived
        )
    }

    // MARK: - Local Client Handling

    private func acceptConnection(_ connection: NWConnection) {
        guard !stopped else {
            connection.cancel()
            return
        }
        let connID = ObjectIdentifier(connection)
        handshakingConnections[connID] = connection
        connection.start(queue: networkQueue)

        Task { [weak self] in
            await self?.handleLocalClient(connection, connID: connID)
        }
    }

    private func handleLocalClient(_ connection: NWConnection, connID: ObjectIdentifier) async {
        var keepOpenForStream = false
        defer {
            handshakingConnections.removeValue(forKey: connID)
            if !keepOpenForStream {
                connection.cancel()
            }
        }

        // Guard handshake with a bounded timeout so stalled local sockets cannot leak.
        let handshakeTimeout = Task {
            try await Task.sleep(for: .seconds(handshakeTimeoutSeconds))
            connection.cancel()
        }

        var buffer = Data()
        let parsed: (proto: ClientProtocol, host: String, port: UInt16)
        do {
            let firstByte = try await EgressConnectionIO.readExact(count: 1, from: connection, buffer: &buffer, maxChunk: 4_096)
            if firstByte[0] == 0x05 {
                let target = try await performSOCKS5Handshake(connection: connection, buffer: &buffer)
                parsed = (.socks5, target.host, target.port)
            } else {
                var fullBuffer = firstByte
                fullBuffer.append(buffer)
                buffer = fullBuffer
                let headerBytes = try await EgressConnectionIO.readHTTPHeaderBlock(
                    from: connection,
                    buffer: &buffer,
                    maxBytes: EgressLimits.maxControlHeaderBytes
                )
                switch EgressHTTPConnectParser.parse(
                    headerBytes: headerBytes,
                    expectedUsername: username,
                    expectedPassword: password
                ) {
                case let .connect(host, port):
                    parsed = (.httpConnect, host, port)
                case .methodNotAllowed:
                    await sendHTTPError(connection, status: "405 Method Not Allowed", body: "Only HTTPS CONNECT is supported.")
                    handshakeTimeout.cancel()
                    return
                case .proxyAuthRequired:
                    await sendHTTPAuthRequired(connection)
                    handshakeTimeout.cancel()
                    return
                case .badRequest:
                    await sendHTTPError(connection, status: "400 Bad Request", body: "Malformed CONNECT request.")
                    handshakeTimeout.cancel()
                    return
                }
            }
        } catch {
            handshakeTimeout.cancel()
            return
        }
        handshakeTimeout.cancel()

        // Local anti-loop & basic safety check BEFORE touching Relay.
        let validatedHost: String
        switch EgressDomainValidator.validateClientRequest(
            host: parsed.host,
            port: parsed.port,
            selfRelayHosts: selfRelayHosts
        ) {
        case let .success(normalized):
            validatedHost = normalized
        case let .failure(reason):
            await sendProtocolReject(connection, proto: parsed.proto, reason: reason)
            return
        }

        // Strictly Fail-Closed if remote Host A is offline or unauthorized.
        guard let session = remoteSession, session.isAuthorized else {
            await sendProtocolUnavailable(connection, proto: parsed.proto)
            return
        }

        let epoch = session.epoch
        let sessionSend = session.send
        let sessionIsEpochCurrent = session.isEpochCurrent
        let streamID = streamIDSequence.next(for: epoch)
        let admissionDeadline = ContinuousClock.now + .seconds(openAckTimeoutSeconds)

        // Observe local TCP termination (e.g. peer TCP RST) while waiting for remote drain
        // slots so dead clients immediately release `pendingDrainAdmissions` and never send `.open` (Review #3①-B).
        let clientTerminated = ClientTerminationLatch()
        EgressConnectionIO.watchTermination(on: connection) {
            clientTerminated.markTerminated()
        }
        defer {
            if !keepOpenForStream {
                EgressConnectionIO.clearTerminalFailureObserver(on: connection)
            }
        }

        var holdingDrainAdmission = false
        while true {
            if clientTerminated.isTerminated || EgressConnectionIO.isTerminated(connection) {
                if holdingDrainAdmission {
                    await flow.cancelPendingDrainAdmission(streamID, expectedEpoch: epoch)
                    wakeSlotDrainWaiters()
                }
                return
            }
            guard !Task.isCancelled, !stopped, let live = remoteSession, live.epoch == epoch, live.isAuthorized else {
                if holdingDrainAdmission {
                    await flow.cancelPendingDrainAdmission(streamID, expectedEpoch: epoch)
                    wakeSlotDrainWaiters()
                }
                await sendProtocolUnavailable(connection, proto: parsed.proto)
                return
            }
            let detachedCloses = streamIDSequence.pendingDetachedCloseCount(for: epoch)
            let liveCloses = pendingCloses.count
            let pendingRemoteCloses = detachedCloses + liveCloses
            switch await flow.tryRegisterOpeningStream(
                streamID,
                expectedEpoch: epoch,
                pendingRemoteCloses: pendingRemoteCloses
            ) {
            case .registered:
                holdingDrainAdmission = false
            case .streamLimitExceeded:
                holdingDrainAdmission = false
                await sendProtocolReject(connection, proto: parsed.proto, reason: .streamLimitExceeded)
                return
            case .epochMismatch:
                holdingDrainAdmission = false
                await sendProtocolUnavailable(connection, proto: parsed.proto)
                return
            case .waitingForRemoteSlotDrain:
                holdingDrainAdmission = true
                let remaining = ContinuousClock.now.duration(to: admissionDeadline)
                guard remaining > .zero else {
                    await flow.cancelPendingDrainAdmission(streamID, expectedEpoch: epoch)
                    holdingDrainAdmission = false
                    wakeSlotDrainWaiters()
                    await sendProtocolUnavailable(connection, proto: parsed.proto)
                    return
                }
                await waitForRemoteSlotDrain(
                    epoch: epoch,
                    observedDetachedCount: detachedCloses,
                    observedLiveCloseCount: liveCloses,
                    clientTerminated: clientTerminated,
                    connection: connection,
                    timeout: remaining
                )
                continue
            }
            break
        }

        // Re-verify BOTH live remote session AND local client liveness before entering
        // `requestRemoteOpen`, keeping `watchTermination` active through `openSendGate`,
        // `openAck` wait, and `activateOpenedStream` until `activeStreams` takes over (Review #3①-B).
        let clientDeadBeforeOpen = clientTerminated.isTerminated || EgressConnectionIO.isTerminated(connection)
        guard
            !clientDeadBeforeOpen,
            !stopped,
            let liveSessionForOpen = remoteSession,
            liveSessionForOpen.epoch == epoch,
            liveSessionForOpen.isAuthorized
        else {
            await flow.closeStream(streamID, expectedEpoch: epoch)
            if remoteSession?.epoch == epoch {
                wakeSlotDrainWaiters()
            }
            if !clientDeadBeforeOpen {
                await sendProtocolUnavailable(connection, proto: parsed.proto)
            }
            return
        }

        // Open remote tunnel stream and WAIT for remote `openAck` before replying success (Review P1).
        let openResult = await requestRemoteOpen(
            streamID: streamID,
            host: validatedHost,
            port: parsed.port,
            session: liveSessionForOpen,
            clientTerminated: clientTerminated,
            connection: connection
        )

        switch openResult {
        case let .accepted(initialPeerWindow):
            if let testPauseHook {
                await testPauseHook(.beforeActivateStream(streamID))
            }
            let clientAlivePreActivate = !clientTerminated.isTerminated && !EgressConnectionIO.isTerminated(connection)
            let preStillPresent = preActiveStreams[streamID]?.epoch == epoch
            let activated: Bool = if preStillPresent, clientAlivePreActivate, !stopped, let preSession = remoteSession, preSession.epoch == epoch, preSession.isAuthorized {
                await flow.activateOpenedStream(streamID, initialPeerWindow: initialPeerWindow, expectedEpoch: epoch)
            } else {
                false
            }
            let preActive = removePreActiveStream(streamID: streamID, epoch: epoch)
            let clientDeadPostActivate = clientTerminated.isTerminated || EgressConnectionIO.isTerminated(connection)
            let remoteClosedAbortively: Bool = if let remoteClose = preActive?.pendingRemoteClose {
                remoteClose != .eof
            } else {
                false
            }
            let preWriteOverflowed = preActive?.writeOverflowed == true
            // Re-check actor reentrancy AFTER awaiting `activateOpenedStream` so a `stop()`,
            // revocation, client TCP RST, pre-active write overflow, abortive remote `.close`,
            // or same-epoch protocol error never registers a stream and always closes Host A's
            // stream when Host A still holds it (Review #5, #8 & #3①-B).
            guard
                activated,
                let preActive,
                !preWriteOverflowed,
                !remoteClosedAbortively,
                !clientDeadPostActivate,
                !stopped,
                let currentSession = remoteSession,
                currentSession.epoch == epoch,
                currentSession.isAuthorized
            else {
                preActive?.writeChannel.finish()
                // Notify Host A only when `preActive` was NOT already claimed by `teardownRemoteWork`,
                // Host A did not already send `.close`, and pre-active overflow did not already send `.protocolError`.
                let needsRemoteClose = preActive != nil && preActive?.pendingRemoteClose == nil && !preWriteOverflowed
                if needsRemoteClose {
                    if stopped, stoppedEpoch == epoch {
                        launchDetachedCloseFlush(
                            closes: [streamID: .disconnected],
                            epoch: epoch,
                            send: sessionSend,
                            isEpochCurrent: sessionIsEpochCurrent
                        )
                    } else if let live = remoteSession, live.epoch == epoch, live.isAuthorized || live.isProtocolFailed {
                        let closeReason: EgressCloseReason = if live.isProtocolFailed {
                            .protocolError
                        } else if clientDeadPostActivate {
                            .reset
                        } else {
                            .disconnected
                        }
                        enqueueCloseNotification(streamID: streamID, reason: closeReason, epoch: epoch)
                    }
                }
                await flow.closeStream(streamID, expectedEpoch: epoch)
                if remoteSession?.epoch == epoch, pendingCloses[streamID] == nil {
                    wakeSlotDrainWaiters()
                }
                if !clientDeadPostActivate {
                    await sendProtocolUnavailable(connection, proto: parsed.proto)
                }
                return
            }

            // Adopt the bounded `writeChannel` created synchronously on `openAck(accepted: true)`
            // so any immediate downstream first chunks from Host A are preserved in FIFO order,
            // while gating `writeTask` behind `replySentGate` so tunnel bytes never interleave
            // before the HTTP 200 / SOCKS5 0x00 handshake reply (Review #5).
            let writeChannel = preActive.writeChannel
            let preActiveEOF = preActive.pendingRemoteClose == .eof
            let replySentGate = EgressStreamIDSequence.DrainWaiter()
            let idleFlush = IdleFlushBox()
            let send = currentSession.send
            let flow = self.flow
            let writeTask = Task { [weak self] in
                defer { idleFlush.cancel() }
                await replySentGate.wait()
                guard !Task.isCancelled else { return }
                for await chunk in writeChannel.stream {
                    guard !Task.isCancelled else { break }
                    do {
                        try await EgressConnectionIO.sendAll(chunk, on: connection)
                        if let delta = await flow.recordLocalWriteCompleted(streamID: streamID, bytes: chunk.count, expectedEpoch: epoch) {
                            idleFlush.cancel()
                            let delivered = await Self.sendWindowUpdateWithRetry(streamID: streamID, delta: delta, epoch: epoch, send: send)
                            if !delivered {
                                await self?.closeSingleStreamIfCurrent(epoch: epoch, streamID: streamID, reason: .reset, notifyPeer: true)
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
                                            epoch: epoch,
                                            streamID: streamID,
                                            delta: delta
                                        )
                                    }
                                }
                            }
                        }
                    } catch {
                        await self?.closeSingleStreamIfCurrent(epoch: epoch, streamID: streamID, reason: .reset, notifyPeer: true)
                        return
                    }
                }
            }

            let placeholderRead = Task<Void, Never> { }
            activeStreams[streamID] = ActiveClientStream(
                streamID: streamID,
                epoch: epoch,
                connection: connection,
                readTask: placeholderRead,
                writeChannel: writeChannel,
                writeTask: writeTask,
                idleFlush: idleFlush
            )
            // Transfer socket ownership exclusively to `activeStreams` / `drainingStreams`
            // BEFORE awaiting `sendAll(200/0x00)` so a graceful remote `.eof` arriving during
            // handshake reply owns write draining and final socket close without premature
            // cancellation by `handleLocalClient` or its `defer` (Review #6).
            keepOpenForStream = true
            handshakingConnections.removeValue(forKey: connID)

            // Continuously observe terminal TCP failures (e.g. OS keepalive timeout while
            // parked in `waitForReadWindow` without active I/O) so dead streams release credits (Review #2).
            EgressConnectionIO.watchTerminalFailure(on: connection) { [weak self] in
                Task {
                    await self?.closeSingleStreamIfCurrent(
                        epoch: epoch,
                        streamID: streamID,
                        reason: .reset,
                        notifyPeer: true
                    )
                }
            }

            if let testPauseHook {
                await testPauseHook(.beforeHandshakeReply(streamID))
            }

            // Now send protocol success response to Surge / local client.
            do {
                switch parsed.proto {
                case .httpConnect:
                    try await EgressConnectionIO.sendAll(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), on: connection)
                case .socks5:
                    try await EgressConnectionIO.sendAll(Data([0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]), on: connection)
                }
                replySentGate.resumeOnce()
            } catch {
                replySentGate.resumeOnce()
                if activeStreams[streamID]?.epoch == epoch {
                    await closeSingleStreamIfCurrent(epoch: epoch, streamID: streamID, reason: .reset, notifyPeer: true)
                } else {
                    abortDrainingStream(for: streamID, epoch: epoch)
                }
                return
            }

            if let testPauseHook {
                await testPauseHook(.afterHandshakeReply(streamID))
            }

            // If Host A already sent `.close(.eof)` during pre-activation (before `activeStreams` existed),
            // hand off to graceful EOF draining now that the 200/SOCKS5 reply has been written (Review #5 & #6).
            if preActiveEOF, activeStreams[streamID]?.epoch == epoch {
                await closeSingleStreamIfCurrent(epoch: epoch, streamID: streamID, reason: .eof, notifyPeer: false)
                return
            }

            // Re-check actor reentrancy after awaiting `sendAll`:
            // - If `activeStreams[streamID]` is already `nil`, either graceful EOF draining
            //   (`drainingStreams`) or abortive teardown already owns `writeTask` and `connection`,
            //   so return WITHOUT cancelling `writeTask` or `connection` (Review #6).
            // - If `activeStreams[streamID]` is still present while stopped/revoked/epoch-changed,
            //   close it abortively through `closeSingleStreamIfCurrent`.
            guard
                !stopped,
                let liveSession = remoteSession,
                liveSession.epoch == epoch,
                liveSession.isAuthorized,
                activeStreams[streamID]?.epoch == epoch
            else {
                if activeStreams[streamID]?.epoch == epoch {
                    await closeSingleStreamIfCurrent(
                        epoch: epoch,
                        streamID: streamID,
                        reason: .reset,
                        notifyPeer: stopped || remoteSession?.isProtocolFailed == true
                    )
                }
                return
            }

            let trailingBytes = buffer
            let maxChunkBytes = currentSession.maxChunkBytes
            let readTask = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.pumpClientToRemote(
                    streamID: streamID,
                    epoch: epoch,
                    connection: connection,
                    initialTrailingBytes: trailingBytes,
                    maxChunkBytes: maxChunkBytes,
                    send: send
                )
            }
            activeStreams[streamID] = ActiveClientStream(
                streamID: streamID,
                epoch: epoch,
                connection: connection,
                readTask: readTask,
                writeChannel: writeChannel,
                writeTask: writeTask,
                idleFlush: idleFlush
            )

        case let .rejected(reason):
            await flow.closeStream(streamID, expectedEpoch: epoch)
            if remoteSession?.epoch == epoch {
                wakeSlotDrainWaiters()
            }
            await sendProtocolReject(connection, proto: parsed.proto, reason: reason)

        case .timedOut:
            // `completePendingOpen` already registered `.close(.timeout)` synchronously before
            // resuming this continuation so a concurrent `stop()` or `resetForProtocolError()`
            // can never drop the close notification (Review #3①-B).
            await flow.closeStream(streamID, expectedEpoch: epoch)
            if remoteSession?.epoch == epoch, pendingCloses[streamID] == nil {
                wakeSlotDrainWaiters()
            }
            switch parsed.proto {
            case .httpConnect:
                await sendHTTPError(connection, status: "504 Gateway Timeout", body: "Remote egress timed out.")
            case .socks5:
                await sendSOCKS5Reply(connection, code: 0x06)
            }

        case .disconnected:
            await flow.closeStream(streamID, expectedEpoch: epoch)
            if remoteSession?.epoch == epoch {
                wakeSlotDrainWaiters()
            }
            await sendProtocolUnavailable(connection, proto: parsed.proto)

        case let .clientDisconnected(openSent):
            if let testPauseHook {
                await testPauseHook(.beforeHandleClientDisconnected(streamID))
            }
            // If `.open` already entered `send`, `completePendingOpen` synchronously registered
            // `.close(.reset)` before removing `pendingOpens[streamID]` and resuming here so a
            // concurrent `stop()` or `resetForProtocolError()` never leaks Host A's stream (Review #3①-B).
            _ = openSent
            await flow.closeStream(streamID, expectedEpoch: epoch)
            if remoteSession?.epoch == epoch, pendingCloses[streamID] == nil {
                wakeSlotDrainWaiters()
            }
        }
    }

    private func performSOCKS5Handshake(
        connection: NWConnection,
        buffer: inout Data
    ) async throws -> (host: String, port: UInt16) {
        let nMethodsData = try await EgressConnectionIO.readExact(count: 1, from: connection, buffer: &buffer)
        let nMethods = Int(nMethodsData[0])
        guard nMethods > 0 else {
            throw EgressConnectionError.protocolViolation("SOCKS5 empty method list.")
        }
        let methods = try await EgressConnectionIO.readExact(count: nMethods, from: connection, buffer: &buffer)
        guard methods.contains(0x02) else {
            try? await EgressConnectionIO.sendAll(Data([0x05, 0xFF]), on: connection)
            throw EgressConnectionError.protocolViolation("SOCKS5 username/password auth required.")
        }
        try await EgressConnectionIO.sendAll(Data([0x05, 0x02]), on: connection)

        // RFC 1929 username/password subnegotiation
        let authHeader = try await EgressConnectionIO.readExact(count: 2, from: connection, buffer: &buffer)
        guard authHeader[0] == 0x01 else {
            try? await EgressConnectionIO.sendAll(Data([0x01, 0x01]), on: connection)
            throw EgressConnectionError.protocolViolation("Unsupported RFC 1929 version.")
        }
        let userLen = Int(authHeader[1])
        let userData = try await EgressConnectionIO.readExact(count: userLen, from: connection, buffer: &buffer)
        let passLenData = try await EgressConnectionIO.readExact(count: 1, from: connection, buffer: &buffer)
        let passLen = Int(passLenData[0])
        let passData = try await EgressConnectionIO.readExact(count: passLen, from: connection, buffer: &buffer)

        let userOK = EgressSecurityHelpers.constantTimeEqual(userData, Data(username.utf8))
        let passOK = EgressSecurityHelpers.constantTimeEqual(passData, Data(password.utf8))
        guard userOK && passOK else {
            try? await EgressConnectionIO.sendAll(Data([0x01, 0x01]), on: connection)
            throw EgressConnectionError.protocolViolation("SOCKS5 authentication failed.")
        }
        try await EgressConnectionIO.sendAll(Data([0x01, 0x00]), on: connection)

        // SOCKS5 request: [VER=5, CMD, RSV=0, ATYP]
        let reqHead = try await EgressConnectionIO.readExact(count: 4, from: connection, buffer: &buffer)
        guard reqHead[0] == 0x05 else {
            throw EgressConnectionError.protocolViolation("Invalid SOCKS5 request version.")
        }
        let cmd = reqHead[1]
        guard cmd == 0x01 else {
            await sendSOCKS5Reply(connection, code: 0x07) // Command not supported (rejects BIND / UDP ASSOCIATE)
            throw EgressConnectionError.protocolViolation("Unsupported SOCKS5 command \(cmd).")
        }
        let atyp = reqHead[3]
        guard atyp == 0x03 else {
            await sendSOCKS5Reply(connection, code: 0x08) // Address type not supported (rejects IPv4 / IPv6 / Fake-IP)
            throw EgressConnectionError.protocolViolation("Only SOCKS5 domain ATYP=0x03 is supported.")
        }
        let domainLenData = try await EgressConnectionIO.readExact(count: 1, from: connection, buffer: &buffer)
        let domainLen = Int(domainLenData[0])
        guard domainLen > 0 else {
            await sendSOCKS5Reply(connection, code: 0x01)
            throw EgressConnectionError.protocolViolation("Empty SOCKS5 domain.")
        }
        let domainData = try await EgressConnectionIO.readExact(count: domainLen, from: connection, buffer: &buffer)
        let portData = try await EgressConnectionIO.readExact(count: 2, from: connection, buffer: &buffer)
        let port = (UInt16(portData[0]) << 8) | UInt16(portData[1])
        // swiftlint:disable:next optional_data_string_conversion - Keep domain validation in the shared Host policy.
        let host = String(decoding: domainData, as: UTF8.self)
        return (host, port)
    }

    private func requestRemoteOpen(
        streamID: UInt32,
        host: String,
        port: UInt16,
        session: RemoteSession,
        clientTerminated: ClientTerminationLatch,
        connection: NWConnection
    ) async -> OpenResult {
        let epoch = session.epoch
        let send = session.send
        let isEpochCurrent = session.isEpochCurrent
        let openSendGate = session.openSendGate
        let initialWindow = await flow.limits.defaultStreamWindowBytes

        if clientTerminated.isTerminated || EgressConnectionIO.isTerminated(connection) {
            return .clientDisconnected(openSent: false)
        }
        guard !stopped, let live = remoteSession, live.epoch == epoch, live.isAuthorized else {
            return .disconnected
        }

        let openSendTracker = OpenSendTracker()
        defer { clientTerminated.setWakeHandler(nil) }

        return await withCheckedContinuation { continuation in
            let timeoutTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .seconds(self?.openAckTimeoutSeconds ?? EgressLimits.openAckTimeoutSeconds))
                    await self?.completePendingOpen(streamID: streamID, expectedEpoch: epoch, result: .timedOut)
                } catch {
                    // Cancelled when openAck arrives or session resets.
                }
            }
            let sendTask = Task { [weak self] in
                guard !Task.isCancelled else { return }
                // Pace burst `.open` sends so 256 simultaneous streams cannot saturate
                // `RelayPeerTransport`'s 224-job queue and reset active streams (Review #1).
                let sent: Bool? = await openSendGate.withPermit {
                    guard
                        let self,
                        !clientTerminated.isTerminated,
                        !EgressConnectionIO.isTerminated(connection),
                        await self.isPendingOpenAuthorized(streamID: streamID, epoch: epoch)
                    else {
                        return nil
                    }
                    // Final synchronous liveness check right before sending `.open` so a client
                    // TCP RST arriving during `openSendGate` wait or actor hop never emits `.open` (Review #3①-B).
                    guard !clientTerminated.isTerminated, !EgressConnectionIO.isTerminated(connection) else {
                        return nil
                    }
                    openSendTracker.markStarted()
                    return await send(
                        EgressTunnelMessage(.open(
                            streamID: streamID,
                            host: host,
                            port: port,
                            initialWindowBytes: initialWindow
                        )),
                        epoch
                    )
                } ?? nil
                guard let sent else { return }
                if !sent {
                    await self?.completePendingOpen(streamID: streamID, expectedEpoch: epoch, result: .disconnected)
                } else {
                    await self?.reconcileSentOpenIfTornDown(
                        streamID: streamID,
                        epoch: epoch,
                        clientDisconnected: clientTerminated.isTerminated || EgressConnectionIO.isTerminated(connection),
                        send: send,
                        isEpochCurrent: isEpochCurrent
                    )
                }
            }
            pendingOpens[streamID] = PendingOpen(
                streamID: streamID,
                epoch: epoch,
                continuation: continuation,
                timeoutTask: timeoutTask,
                sendTask: sendTask
            )
            clientTerminated.setWakeHandler { [weak self] in
                Task { [weak self] in
                    await self?.completePendingOpen(
                        streamID: streamID,
                        expectedEpoch: epoch,
                        result: .clientDisconnected(openSent: openSendTracker.wasStarted)
                    )
                }
            }
        }
    }

    private func isPendingOpenAuthorized(streamID: UInt32, epoch: UUID) -> Bool {
        guard
            !stopped,
            let live = remoteSession,
            live.epoch == epoch,
            live.isAuthorized,
            pendingOpens[streamID]?.epoch == epoch
        else {
            return false
        }
        return true
    }

    private func reconcileSentOpenIfTornDown(
        streamID: UInt32,
        epoch: UUID,
        clientDisconnected: Bool,
        send: @escaping SendClosure,
        isEpochCurrent: EpochValidityClosure?
    ) {
        guard
            pendingOpens[streamID]?.epoch != epoch,
            preActiveStreams[streamID]?.epoch != epoch,
            activeStreams[streamID]?.epoch != epoch
        else { return }
        if stopped, stoppedEpoch == epoch {
            launchDetachedCloseFlush(
                closes: [streamID: .disconnected],
                epoch: epoch,
                send: send,
                isEpochCurrent: isEpochCurrent
            )
        } else if let live = remoteSession, live.epoch == epoch, live.isProtocolFailed {
            enqueueCloseNotification(streamID: streamID, reason: .protocolError, epoch: epoch)
        } else if clientDisconnected, let live = remoteSession, live.epoch == epoch, live.isAuthorized {
            // Client RST raced with in-flight `send(.open)` completing: ensure a `.close(.reset)`
            // is ordered after the sent `.open` so Host A never leaks the remote stream.
            enqueueCloseNotification(streamID: streamID, reason: .reset, epoch: epoch)
        }
    }

    private func completePendingOpen(streamID: UInt32, expectedEpoch: UUID, result: OpenResult) {
        guard let pending = pendingOpens[streamID], pending.epoch == expectedEpoch else { return }
        // Synchronously enqueue any required remote `.close` BEFORE removing `pendingOpens[streamID]`
        // and resuming `continuation`, so `stop()` or `resetForProtocolError()` interleaved before
        // `handleLocalClient` resumes still flushes Host A's stream cleanup (Review #3①-B).
        switch result {
        case .timedOut:
            enqueueCloseNotification(streamID: streamID, reason: .timeout, epoch: expectedEpoch)
        case let .clientDisconnected(openSent) where openSent:
            enqueueCloseNotification(streamID: streamID, reason: .reset, epoch: expectedEpoch)
        case .accepted,
             .rejected,
             .disconnected,
             .clientDisconnected:
            break
        }
        pendingOpens.removeValue(forKey: streamID)
        pending.timeoutTask.cancel()
        pending.sendTask.cancel()
        pending.continuation.resume(returning: result)
    }

    private func pumpClientToRemote(
        streamID: UInt32,
        epoch: UUID,
        connection: NWConnection,
        initialTrailingBytes: Data,
        maxChunkBytes: Int,
        send: @escaping SendClosure
    ) async {
        var remainingInitial = initialTrailingBytes
        while !Task.isCancelled {
            if !remainingInitial.isEmpty {
                let targetBytes = min(maxChunkBytes, remainingInitial.count)
                let granted = await flow.acquireSendPermit(streamID: streamID, maxBytes: targetBytes, expectedEpoch: epoch)
                guard granted > 0, !Task.isCancelled else { break }
                let take = min(granted, remainingInitial.count)
                let chunk = Data(remainingInitial.prefix(take))
                remainingInitial.removeFirst(take)
                if take < granted {
                    await flow.returnUnusedBytes(streamID: streamID, unusedBytes: granted - take, expectedEpoch: epoch)
                }
                let sent = await send(EgressTunnelMessage(.data(streamID: streamID, payload: chunk)), epoch)
                await flow.didCompleteForwarding(streamID: streamID, bytes: chunk.count, succeeded: sent, expectedEpoch: epoch)
                guard sent else {
                    await closeSingleStreamIfCurrent(epoch: epoch, streamID: streamID, reason: .reset, notifyPeer: true)
                    return
                }
                continue
            }

            // Wait for peer/pair capacity WITHOUT reserving budget while idle (Review #4).
            let readLimit = await flow.waitForReadWindow(streamID: streamID, maxBytes: maxChunkBytes, expectedEpoch: epoch)
            guard readLimit > 0, !Task.isCancelled else { break }

            do {
                let result = try await EgressConnectionIO.receiveChunk(from: connection, minLength: 1, maxLength: readLimit)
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
                            // Notify peer on live-Relay send rejection so Host A does not leak stream (Review #8).
                            await closeSingleStreamIfCurrent(epoch: epoch, streamID: streamID, reason: .reset, notifyPeer: true)
                            return
                        }
                    }
                }
                if result.isEOF {
                    await closeSingleStreamIfCurrent(epoch: epoch, streamID: streamID, reason: .eof, notifyPeer: true)
                    return
                }
            } catch is CancellationError {
                return
            } catch EgressConnectionError.cancelled {
                return
            } catch {
                await closeSingleStreamIfCurrent(epoch: epoch, streamID: streamID, reason: .reset, notifyPeer: true)
                return
            }
        }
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

    // MARK: - Remote Inbound Dispatch

    private func handleRemoteInbound(epoch: UUID, message: EgressTunnelMessage) async {
        guard var session = remoteSession, session.epoch == epoch else { return }

        switch message.operation {
        case let .policyUpdate(authorized):
            let wasAuthorized = session.isAuthorized
            session.isAuthorized = authorized
            remoteSession = session
            if wasAuthorized, !authorized {
                await teardownRemoteWork(reason: .revoked, notifyPeer: false)
            }

        case let .openAck(streamID, accepted, initialWindowBytes, rejectReason):
            if accepted {
                if pendingOpens[streamID]?.epoch == epoch {
                    // Synchronously stage a bounded inbound write channel before removing `pendingOpens`
                    // so immediate downstream `.data`/`.close` frames arriving before `activateOpenedStream`
                    // finishes are buffered in FIFO order instead of dropped (Review #5).
                    preActiveStreams[streamID] = PreActiveStream(
                        epoch: epoch,
                        writeChannel: EgressInboundChannel<Data>(capacity: EgressLimits.maxStreamWriteQueuedMessages)
                    )
                    completePendingOpen(streamID: streamID, expectedEpoch: epoch, result: .accepted(initialWindowBytes: initialWindowBytes))
                } else if activeStreams[streamID]?.epoch != epoch, preActiveStreams[streamID]?.epoch != epoch {
                    // Late accepted `openAck` for an already cancelled/stopped pending open: notify Host A (Review #5).
                    enqueueCloseNotification(streamID: streamID, reason: .disconnected, epoch: epoch)
                }
            } else {
                completePendingOpen(streamID: streamID, expectedEpoch: epoch, result: .rejected(rejectReason ?? .dialFailed))
            }

        case let .data(streamID, payload):
            if let active = activeStreams[streamID], active.epoch == epoch {
                if !payload.isEmpty, !active.writeChannel.enqueue(payload) {
                    logger.warning("Local client TCP write queue overflow for stream \(streamID); resetting")
                    await closeSingleStreamIfCurrent(epoch: epoch, streamID: streamID, reason: .protocolError, notifyPeer: true)
                }
            } else if var pre = preActiveStreams[streamID], pre.epoch == epoch {
                if !payload.isEmpty, pre.pendingRemoteClose == nil, !pre.writeOverflowed {
                    if !pre.writeChannel.enqueue(payload) {
                        logger.warning("Local client pre-active TCP write queue overflow for stream \(streamID); resetting")
                        pre.writeOverflowed = true
                        pre.writeChannel.finish()
                        preActiveStreams[streamID] = pre
                        enqueueCloseNotification(streamID: streamID, reason: .protocolError, epoch: epoch)
                    }
                }
            }

        case let .windowUpdate(streamID, deltaBytes):
            await flow.receiveWindowUpdate(streamID: streamID, deltaBytes: deltaBytes, expectedEpoch: epoch)

        case let .close(streamID, reason):
            if pendingOpens[streamID]?.epoch == epoch {
                completePendingOpen(streamID: streamID, expectedEpoch: epoch, result: .disconnected)
            } else if var pre = preActiveStreams[streamID], pre.epoch == epoch {
                if pre.pendingRemoteClose == nil {
                    pre.pendingRemoteClose = reason
                    preActiveStreams[streamID] = pre
                }
            } else {
                await closeSingleStreamIfCurrent(epoch: epoch, streamID: streamID, reason: reason, notifyPeer: false)
            }

        case .open:
            break
        }
    }

    private func closeSingleStreamIfCurrent(
        epoch: UUID,
        streamID: UInt32,
        reason: EgressCloseReason,
        notifyPeer: Bool
    ) async {
        guard let session = remoteSession, session.epoch == epoch else { return }
        let sessionSend = session.send
        let sessionIsEpochCurrent = session.isEpochCurrent
        let active: ActiveClientStream? = if activeStreams[streamID]?.epoch == epoch {
            activeStreams.removeValue(forKey: streamID)
        } else {
            nil
        }
        pendingWindowUpdates.removeValue(forKey: streamID)
        let allowGracefulDrain = reason == .eof && !stopped && session.isAuthorized
        // Atomically transition `active` into `drainingStreams` (or cancel abortively)
        // in the same synchronous actor turn BEFORE awaiting `flow.closeStream`, so a
        // concurrent revocation/disconnect/stop can never miss this connection (Review #3).
        if let active {
            EgressConnectionIO.clearTerminalFailureObserver(on: active.connection)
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
                        await EgressConnectionIO.sendEOF(on: active.connection)
                    }
                    active.connection.cancel()
                    await self?.finishDrainingStream(drainID: drainID)
                }
                drainingStreams[drainID] = DrainingClientStream(
                    streamID: streamID,
                    epoch: epoch,
                    task: drainTask,
                    abort: {
                        active.writeTask.cancel()
                        active.connection.cancel()
                    }
                )
            } else {
                active.writeTask.cancel()
                active.connection.cancel()
            }
        }
        // Record any peer `.close` BEFORE releasing the local `flow` slot so remote occupancy
        // (`flow + pendingCloses + detachedCloses`) is strictly conserved until delivery (Review #3①-A).
        if notifyPeer, active != nil {
            if !stopped, remoteSession?.epoch == epoch {
                enqueueCloseNotification(streamID: streamID, reason: reason, epoch: epoch)
            } else if stopped, remoteSession?.epoch == epoch {
                // `stop()` is awaiting listener cancellation on the same live Relay epoch:
                // record in `pendingCloses` so `stop()` flushes it via `launchDetachedCloseFlush` (Review #8).
                pendingCloses[streamID] = reason
            } else if stopped, remoteSession == nil {
                // `stop()` already finished clearing `remoteSession`: flush directly so Host A
                // never leaks the remote stream and subsequent restarts count this close (Review #8 & #3①-A).
                launchDetachedCloseFlush(
                    closes: [streamID: reason],
                    epoch: epoch,
                    send: sessionSend,
                    isEpochCurrent: sessionIsEpochCurrent
                )
            }
        }
        await flow.closeStream(streamID, expectedEpoch: epoch)
        // Wake admission waiters only if Host A already closed this stream (`!notifyPeer`),
        // no active stream existed, or `.close` already completed delivery while suspending.
        if remoteSession?.epoch == epoch, !notifyPeer || active == nil || pendingCloses[streamID] == nil {
            wakeSlotDrainWaiters()
        }
    }

    private func enqueueCloseNotification(
        streamID: UInt32,
        reason: EgressCloseReason,
        epoch: UUID
    ) {
        guard !stopped, let session = remoteSession, session.epoch == epoch else { return }
        pendingCloses[streamID] = reason
        startControlFlushIfNeeded(epoch: session.epoch)
    }

    private func enqueueIdleWindowUpdateIfCurrent(
        epoch: UUID,
        streamID: UInt32,
        delta: Int
    ) {
        guard delta > 0, !stopped, let session = remoteSession, session.epoch == epoch, activeStreams[streamID] != nil else {
            return
        }
        pendingWindowUpdates[streamID, default: 0] += delta
        startControlFlushIfNeeded(epoch: session.epoch)
    }

    private func startControlFlushIfNeeded(epoch: UUID) {
        guard controlFlushTask == nil else { return }
        let backoffs = controlRetryBackoffsMilliseconds
        let sustainedDelay = sustainedControlRetryIntervalMilliseconds
        controlFlushTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let self else { return }
                let batch = await self.claimPendingControlBatch(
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
                await self.completeControlBatch(epoch: epoch, results: results)
                if allDelivered {
                    attempt = 0
                    continue
                }
                if anyDelivered {
                    attempt = 0
                }
                // Relay queue saturated: keep retrying control delivery while this epoch remains
                // live without tearing down unrelated healthy streams (Review #8).
                let delayMs = attempt < backoffs.count ? backoffs[attempt] : sustainedDelay
                attempt += 1
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
        }
    }

    private func claimPendingControlBatch(epoch: UUID, maxCount: Int) -> [PendingControlDispatch] {
        guard !stopped, let session = remoteSession, session.epoch == epoch else {
            controlFlushTask = nil
            return []
        }
        let budget = max(1, maxCount)
        var batch: [PendingControlDispatch] = []
        batch.reserveCapacity(budget)
        var claimedStreams = Set<UInt32>()

        // Prune stale window updates for closed streams before scheduling.
        for streamID in Array(pendingWindowUpdates.keys) {
            if activeStreams[streamID] == nil || pendingCloses[streamID] != nil || (pendingWindowUpdates[streamID] ?? 0) <= 0 {
                pendingWindowUpdates.removeValue(forKey: streamID)
            }
        }

        // Reserve a fair slice for healthy streams' idle window updates during bulk closes,
        // using round-robin cursors so active low-numbered streams never starve higher IDs (Review #3②).
        let orderedWindowIDs = EgressControlScheduler.roundRobinStreamIDs(
            pendingWindowUpdates.keys,
            after: lastWindowControlStreamID
        )
        let orderedCloseIDs = EgressControlScheduler.roundRobinStreamIDs(
            pendingCloses.keys,
            after: lastCloseControlStreamID
        )
        let reservedWindowCount = orderedCloseIDs.isEmpty ? budget : min(orderedWindowIDs.count, max(1, budget / 4))

        for streamID in orderedWindowIDs.prefix(reservedWindowCount) where batch.count < budget {
            guard let delta = pendingWindowUpdates[streamID], delta > 0 else { continue }
            claimedStreams.insert(streamID)
            lastWindowControlStreamID = streamID
            batch.append(PendingControlDispatch(
                key: .windowUpdate(streamID, delta),
                message: EgressTunnelMessage(.windowUpdate(streamID: streamID, deltaBytes: delta)),
                send: session.send
            ))
        }

        for streamID in orderedCloseIDs where batch.count < budget {
            guard let reason = pendingCloses[streamID], claimedStreams.insert(streamID).inserted else { continue }
            lastCloseControlStreamID = streamID
            batch.append(PendingControlDispatch(
                key: .close(streamID, reason),
                message: EgressTunnelMessage(.close(streamID: streamID, reason: reason)),
                send: session.send
            ))
        }

        for streamID in orderedWindowIDs.dropFirst(reservedWindowCount) where batch.count < budget {
            guard let delta = pendingWindowUpdates[streamID], delta > 0, claimedStreams.insert(streamID).inserted else { continue }
            lastWindowControlStreamID = streamID
            batch.append(PendingControlDispatch(
                key: .windowUpdate(streamID, delta),
                message: EgressTunnelMessage(.windowUpdate(streamID: streamID, deltaBytes: delta)),
                send: session.send
            ))
        }

        if batch.isEmpty {
            controlFlushTask = nil
        }
        return batch
    }

    private func completeControlBatch(epoch: UUID, results: [(PendingControlKey, Bool)]) {
        guard let session = remoteSession, session.epoch == epoch else { return }
        var releasedRemoteClose = false
        for (key, delivered) in results where delivered {
            switch key {
            case let .close(streamID, reason):
                if pendingCloses[streamID] == reason {
                    pendingCloses.removeValue(forKey: streamID)
                    releasedRemoteClose = true
                }
            case let .windowUpdate(streamID, sentDelta):
                if let remaining = pendingWindowUpdates[streamID] {
                    let updated = remaining - sentDelta
                    if updated > 0 {
                        pendingWindowUpdates[streamID] = updated
                    } else {
                        pendingWindowUpdates.removeValue(forKey: streamID)
                    }
                }
            }
        }
        if releasedRemoteClose {
            wakeSlotDrainWaiters()
        }
    }

    /// Flushes remaining `.close` notifications after `LocalEgressProxy.stop()` on a
    /// still-live Relay epoch with bounded concurrency across distinct streams until
    /// delivered or the epoch ends, while updating `streamIDSequence` so a restarted
    /// listener on the same epoch waits for freed remote slots instead of oversubscribing (Review #8 & #3①).
    private func launchDetachedCloseFlush(
        closes: [UInt32: EgressCloseReason],
        epoch: UUID,
        send: @escaping SendClosure,
        isEpochCurrent: EpochValidityClosure?
    ) {
        let sorted = closes.sorted { $0.key < $1.key }
        guard !sorted.isEmpty else { return }
        let sequence = streamIDSequence
        sequence.registerDetachedCloses(sorted.map(\.key), for: epoch)
        let backoffs = controlRetryBackoffsMilliseconds
        let sustainedDelay = sustainedControlRetryIntervalMilliseconds
        let maxConcurrency = min(sorted.count, EgressLimits.maxInFlightControlFlushes)
        Task {
            await withTaskGroup(of: Void.self) { group in
                var nextIndex = 0
                func enqueueNext() {
                    guard nextIndex < sorted.count else { return }
                    let (streamID, reason) = sorted[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        defer { sequence.markDetachedCloseCompleted(streamID, for: epoch) }
                        let message = EgressTunnelMessage(.close(streamID: streamID, reason: reason))
                        var attempt = 0
                        while !Task.isCancelled {
                            if let isEpochCurrent, await !isEpochCurrent(epoch) {
                                sequence.clearDetachedCloses(for: epoch)
                                return
                            }
                            if await send(message, epoch) {
                                return
                            }
                            if isEpochCurrent == nil, attempt >= backoffs.count + Self.maxUnmonitoredPostStopRetries {
                                return
                            }
                            let delayMs = attempt < backoffs.count ? backoffs[attempt] : sustainedDelay
                            attempt += 1
                            try? await Task.sleep(for: .milliseconds(delayMs))
                        }
                    }
                }
                for _ in 0..<maxConcurrency {
                    enqueueNext()
                }
                while await group.next() != nil {
                    enqueueNext()
                }
            }
        }
    }

    private func waitForRemoteSlotDrain(
        epoch: UUID,
        observedDetachedCount: Int,
        observedLiveCloseCount: Int,
        clientTerminated: ClientTerminationLatch,
        connection: NWConnection,
        timeout: Duration
    ) async {
        // Re-check actor state and client liveness synchronously before installing the waiter so
        // a concurrent `stop()`, revocation, epoch rotation, completed live `.close`, or client
        // TCP RST can never park a waiter.
        guard
            !Task.isCancelled,
            !stopped,
            !clientTerminated.isTerminated,
            !EgressConnectionIO.isTerminated(connection),
            let live = remoteSession,
            live.epoch == epoch,
            live.isAuthorized
        else {
            return
        }
        if pendingCloses.count != observedLiveCloseCount {
            return
        }
        let waiter = EgressStreamIDSequence.DrainWaiter()
        let waiterID = waiter.id
        let sequence = streamIDSequence
        let wake: @Sendable () -> Void = {
            sequence.removeWaiter(id: waiterID, for: epoch)
            waiter.resumeOnce()
        }
        slotDrainWaiters[waiterID] = wake
        clientTerminated.setWakeHandler(wake)
        let timeoutTask = Task {
            try? await Task.sleep(for: timeout)
            wake()
        }
        defer {
            timeoutTask.cancel()
            clientTerminated.setWakeHandler(nil)
            slotDrainWaiters.removeValue(forKey: waiterID)
            sequence.removeWaiter(id: waiterID, for: epoch)
        }
        if observedDetachedCount > 0 {
            await sequence.waitForDetachedCloseProgress(
                for: epoch,
                observedCount: observedDetachedCount,
                waiter: waiter
            )
        } else {
            await waiter.wait()
        }
    }

    private func wakeSlotDrainWaiters() {
        let waiters = Array(slotDrainWaiters.values)
        slotDrainWaiters.removeAll()
        for wake in waiters {
            wake()
        }
    }

    private func removePreActiveStream(streamID: UInt32, epoch: UUID) -> PreActiveStream? {
        guard preActiveStreams[streamID]?.epoch == epoch else { return nil }
        return preActiveStreams.removeValue(forKey: streamID)
    }

    private func finishDrainingStream(drainID: UUID) {
        drainingStreams.removeValue(forKey: drainID)
    }

    private func abortDrainingStream(for streamID: UInt32, epoch: UUID) {
        let matchingIDs = drainingStreams.compactMap { id, entry in
            entry.streamID == streamID && entry.epoch == epoch ? id : nil
        }
        for drainID in matchingIDs {
            if let entry = drainingStreams.removeValue(forKey: drainID) {
                entry.task.cancel()
                entry.abort()
            }
        }
    }

    private func teardownRemoteWork(reason: EgressCloseReason, notifyPeer: Bool) async {
        wakeSlotDrainWaiters()
        let currentSession = remoteSession
        let opens = pendingOpens
        pendingOpens.removeAll()
        let preActive = preActiveStreams
        preActiveStreams.removeAll()
        let draining = drainingStreams
        drainingStreams.removeAll()
        let streams = activeStreams
        activeStreams.removeAll()
        pendingWindowUpdates.removeAll()

        for (_, pending) in opens {
            pending.timeoutTask.cancel()
            pending.sendTask.cancel()
            pending.continuation.resume(returning: .disconnected)
        }
        for (_, pre) in preActive {
            pre.writeChannel.finish()
        }
        for (_, entry) in draining {
            entry.task.cancel()
            entry.abort()
        }
        for (streamID, active) in streams {
            EgressConnectionIO.clearTerminalFailureObserver(on: active.connection)
            active.readTask.cancel()
            active.idleFlush.cancel()
            active.writeChannel.finish()
            active.writeTask.cancel()
            active.connection.cancel()
            if notifyPeer, currentSession != nil {
                pendingCloses[streamID] = reason
            }
        }
        if notifyPeer, currentSession != nil {
            for streamID in opens.keys {
                pendingCloses[streamID] = reason
            }
            for (streamID, pre) in preActive where pre.pendingRemoteClose == nil && !pre.writeOverflowed {
                pendingCloses[streamID] = reason
            }
            if !stopped, let session = currentSession, !pendingCloses.isEmpty {
                startControlFlushIfNeeded(epoch: session.epoch)
            }
        }
        let resetEpoch = currentSession?.epoch ?? UUID()
        _ = await flow.reset(newEpoch: resetEpoch)
    }

    // MARK: - Protocol Replies

    private func sendHTTPAuthRequired(_ connection: NWConnection) async {
        let response = "HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"CtrlX Egress\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        try? await EgressConnectionIO.sendAll(Data(response.utf8), on: connection)
    }

    private func sendHTTPError(_ connection: NWConnection, status: String, body: String) async {
        let bodyData = Data(body.utf8)
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        var full = Data(response.utf8)
        full.append(bodyData)
        try? await EgressConnectionIO.sendAll(full, on: connection)
    }

    private func sendSOCKS5Reply(_ connection: NWConnection, code: UInt8) async {
        try? await EgressConnectionIO.sendAll(Data([0x05, code, 0x00, 0x01, 0, 0, 0, 0, 0, 0]), on: connection)
    }

    private func sendProtocolUnavailable(_ connection: NWConnection, proto: ClientProtocol) async {
        switch proto {
        case .httpConnect:
            await sendHTTPError(connection, status: "503 Service Unavailable", body: "Remote egress host is unavailable or unauthorized.")
        case .socks5:
            await sendSOCKS5Reply(connection, code: 0x04)
        }
    }

    private func sendProtocolReject(_ connection: NWConnection, proto: ClientProtocol, reason: EgressRejectReason) async {
        // Align remote `.unauthorized` with local Fail-Closed error codes (HTTP 503 / SOCKS5 0x04) (Review #10).
        if reason == .unauthorized {
            await sendProtocolUnavailable(connection, proto: proto)
            return
        }
        switch proto {
        case .httpConnect:
            let (status, message) = switch reason {
            case .unauthorized,
                 .domainNotAllowed,
                 .portNotAllowed,
                 .ssrfBlocked,
                 .loopBlocked,
                 .upstreamUntrusted:
                ("403 Forbidden", "Egress request rejected (\(reason.rawValue)).")
            case .streamLimitExceeded,
                 .unsupportedTransport,
                 .pacUnsupported:
                ("503 Service Unavailable", "Egress temporarily unavailable (\(reason.rawValue)).")
            case .dialFailed:
                ("502 Bad Gateway", "Remote egress failed to connect to upstream.")
            }
            await sendHTTPError(connection, status: status, body: message)

        case .socks5:
            let code: UInt8 = switch reason {
            case .unauthorized,
                 .domainNotAllowed,
                 .portNotAllowed,
                 .ssrfBlocked,
                 .loopBlocked,
                 .upstreamUntrusted:
                0x02 // Connection not allowed by ruleset
            case .dialFailed:
                0x05 // Connection refused / unreachable
            case .streamLimitExceeded,
                 .unsupportedTransport,
                 .pacUnsupported:
                0x01 // General SOCKS server failure
            }
            await sendSOCKS5Reply(connection, code: code)
        }
    }
}
