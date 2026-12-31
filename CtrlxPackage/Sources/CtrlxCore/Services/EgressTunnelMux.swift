import CtrlxNetworking
import Foundation

/// Configurable limits for `EgressFlowController` (defaults match `EgressLimits`).
public struct EgressFlowLimits: Sendable, Equatable {
    public let maxConcurrentStreams: Int
    public let maxPairInFlightBytes: Int
    public let maxPairInFlightMessages: Int
    public let defaultStreamWindowBytes: Int
    public let windowUpdateThresholdBytes: Int

    public static let `default` = Self(
        maxConcurrentStreams: EgressLimits.maxConcurrentStreams,
        maxPairInFlightBytes: EgressLimits.maxPairInFlightBytes,
        maxPairInFlightMessages: EgressLimits.maxPairInFlightMessages,
        defaultStreamWindowBytes: EgressLimits.defaultStreamWindowBytes,
        windowUpdateThresholdBytes: EgressLimits.windowUpdateThresholdBytes
    )

    public init(
        maxConcurrentStreams: Int = EgressLimits.maxConcurrentStreams,
        maxPairInFlightBytes: Int = EgressLimits.maxPairInFlightBytes,
        maxPairInFlightMessages: Int = EgressLimits.maxPairInFlightMessages,
        defaultStreamWindowBytes: Int = EgressLimits.defaultStreamWindowBytes,
        windowUpdateThresholdBytes: Int = EgressLimits.windowUpdateThresholdBytes
    ) {
        self.maxConcurrentStreams = max(1, maxConcurrentStreams)
        self.maxPairInFlightBytes = max(1, maxPairInFlightBytes)
        self.maxPairInFlightMessages = max(1, maxPairInFlightMessages)
        self.defaultStreamWindowBytes = max(1, defaultStreamWindowBytes)
        self.windowUpdateThresholdBytes = max(1, windowUpdateThresholdBytes)
    }
}

/// Shared per-pairing egress stream & credit flow-control state machine.
///
/// Enforces BOTH per-stream credit windows (end-to-end TCP backpressure) AND
/// unified pair-wide caps (`maxPairInFlightBytes` + `maxPairInFlightMessages`),
/// preventing `maxConcurrentStreams × 256 KiB` aggregate overflow and small-packet flooding.
public actor EgressFlowController {
    public struct Diagnostics: Sendable, Equatable {
        public let epoch: UUID
        public let activeStreamCount: Int
        public let pairUnackedPeerBytes: Int
        public let pairInFlightMessages: Int
        public let waitingReaderCount: Int
        public let totalBytesSent: UInt64
        public let totalBytesReceived: UInt64
        public let totalStreamsOpened: UInt64
        public let rejectedStreams: UInt64
    }

    private enum StreamPhase {
        case opening
        case open
    }

    private struct StreamState {
        package var phase: StreamPhase
        package var peerSendCredit: Int
        package var unackedPeerBytes: Int
        package var inFlightMessages: Int
        package var pendingLocalConsumedBytes: Int
    }

    private struct PermitWaiter {
        package let id: UUID
        package let streamID: UInt32
        package let maxBytes: Int
        package let expectedEpoch: UUID
        package let reserve: Bool
        package let continuation: CheckedContinuation<Int, Never>
    }

    public let limits: EgressFlowLimits
    public private(set) var epoch = UUID()

    private var streams: [UInt32: StreamState] = [:]
    private var pendingDrainAdmissions: Set<UInt32> = []
    private var waiters: [PermitWaiter] = []
    private var pairUnackedPeerBytes = 0
    private var pairInFlightMessages = 0
    private var totalBytesSent: UInt64 = 0
    private var totalBytesReceived: UInt64 = 0
    private var totalStreamsOpened: UInt64 = 0
    private var rejectedStreams: UInt64 = 0

    public init(limits: EgressFlowLimits = .default) {
        self.limits = limits
    }

    public var diagnostics: Diagnostics {
        Diagnostics(
            epoch: epoch,
            activeStreamCount: streams.count,
            pairUnackedPeerBytes: pairUnackedPeerBytes,
            pairInFlightMessages: pairInFlightMessages,
            waitingReaderCount: waiters.count,
            totalBytesSent: totalBytesSent,
            totalBytesReceived: totalBytesReceived,
            totalStreamsOpened: totalStreamsOpened,
            rejectedStreams: rejectedStreams
        )
    }

    public func isStreamActive(_ streamID: UInt32, expectedEpoch: UUID) -> Bool {
        epoch == expectedEpoch && streams[streamID] != nil
    }

    public enum OpeningRegistrationResult: Sendable, Equatable {
        case registered
        case streamLimitExceeded
        case waitingForRemoteSlotDrain
        case epochMismatch
    }

    /// Registers a stream in `.opening` state (Viewer side before `openAck`).
    /// Immediately consumes a concurrency slot so pending opens cannot exceed `maxConcurrentStreams`.
    public func registerOpeningStream(_ streamID: UInt32, expectedEpoch: UUID) -> Bool {
        tryRegisterOpeningStream(streamID, expectedEpoch: expectedEpoch, pendingRemoteCloses: 0) == .registered
    }

    /// Atomically enforces BOTH the local concurrent budget (`streams + queued drain waiters <= maxConcurrentStreams`)
    /// AND remote slot occupancy (`streams + pendingRemoteCloses <= maxConcurrentStreams`) across
    /// live pending `.close` notifications and a stopped prior listener's detached closes (Review #3①-A & #3①-B).
    ///
    /// - Returns `.streamLimitExceeded` immediately when local active + waiting requests already
    ///   reach `limits.maxConcurrentStreams` (never stalls over-limit traffic during drain).
    /// - Returns `.waitingForRemoteSlotDrain` (reserving a local admission slot without recording a
    ///   rejection) when local capacity remains available but remote slots are still draining.
    public func tryRegisterOpeningStream(
        _ streamID: UInt32,
        expectedEpoch: UUID,
        pendingRemoteCloses: Int
    ) -> OpeningRegistrationResult {
        guard epoch == expectedEpoch else { return .epochMismatch }
        guard streams[streamID] == nil else {
            pendingDrainAdmissions.remove(streamID)
            rejectedStreams += 1
            return .streamLimitExceeded
        }
        let alreadyWaiting = pendingDrainAdmissions.contains(streamID)
        let localBudgetUsed = streams.count + pendingDrainAdmissions.count - (alreadyWaiting ? 1 : 0)
        guard localBudgetUsed < limits.maxConcurrentStreams else {
            pendingDrainAdmissions.remove(streamID)
            rejectedStreams += 1
            return .streamLimitExceeded
        }
        let reserved = max(0, pendingRemoteCloses)
        if reserved > 0, streams.count + reserved >= limits.maxConcurrentStreams {
            pendingDrainAdmissions.insert(streamID)
            return .waitingForRemoteSlotDrain
        }
        pendingDrainAdmissions.remove(streamID)
        streams[streamID] = StreamState(
            phase: .opening,
            peerSendCredit: 0,
            unackedPeerBytes: 0,
            inFlightMessages: 0,
            pendingLocalConsumedBytes: 0
        )
        totalStreamsOpened += 1
        return .registered
    }

    /// Releases a reserved drain-admission slot when a waiting request exits via timeout,
    /// cancellation, revocation, disconnect, or proxy stop (Review #3①-B).
    public func cancelPendingDrainAdmission(_ streamID: UInt32, expectedEpoch: UUID) {
        guard epoch == expectedEpoch else { return }
        pendingDrainAdmissions.remove(streamID)
    }

    public var pendingDrainAdmissionCount: Int {
        pendingDrainAdmissions.count
    }

    /// Transitions an `.opening` stream to `.open` once `openAck(accepted: true)` arrives.
    public func activateOpenedStream(_ streamID: UInt32, initialPeerWindow: Int, expectedEpoch: UUID) -> Bool {
        guard epoch == expectedEpoch, var state = streams[streamID], state.phase == .opening else {
            return false
        }
        state.phase = .open
        state.peerSendCredit = clampInitialWindow(initialPeerWindow)
        streams[streamID] = state
        wakeEligibleWaiters()
        return true
    }

    /// Directly opens a stream with an initial peer receive window (Host side on valid `open`).
    public func openStream(_ streamID: UInt32, initialPeerWindow: Int, expectedEpoch: UUID) -> Bool {
        guard epoch == expectedEpoch else { return false }
        guard streams[streamID] == nil, streams.count < limits.maxConcurrentStreams else {
            rejectedStreams += 1
            return false
        }
        streams[streamID] = StreamState(
            phase: .open,
            peerSendCredit: clampInitialWindow(initialPeerWindow),
            unackedPeerBytes: 0,
            inFlightMessages: 0,
            pendingLocalConsumedBytes: 0
        )
        totalStreamsOpened += 1
        return true
    }

    /// Waits until both the stream's peer window and the pair-wide budgets have capacity
    /// WITHOUT reserving pair-wide bytes or message slots while an idle socket waits for data.
    ///
    /// Callers follow a successful read with `acquireSendPermit` before forwarding into Relay,
    /// ensuring idle long-lived streams hold zero pair budget while active sends stay strictly bounded.
    public func waitForReadWindow(streamID: UInt32, maxBytes: Int, expectedEpoch: UUID) async -> Int {
        guard maxBytes > 0, epoch == expectedEpoch else { return 0 }
        if let limit = tryPeekReadWindow(streamID: streamID, maxBytes: maxBytes, expectedEpoch: expectedEpoch) {
            return limit
        }
        guard let state = streams[streamID], state.phase == .open else {
            return 0
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: 0)
                    return
                }
                if let limit = tryPeekReadWindow(streamID: streamID, maxBytes: maxBytes, expectedEpoch: expectedEpoch) {
                    continuation.resume(returning: limit)
                    return
                }
                guard epoch == expectedEpoch, let current = streams[streamID], current.phase == .open else {
                    continuation.resume(returning: 0)
                    return
                }
                waiters.append(PermitWaiter(
                    id: waiterID,
                    streamID: streamID,
                    maxBytes: maxBytes,
                    expectedEpoch: expectedEpoch,
                    reserve: false,
                    continuation: continuation
                ))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    /// Acquires send capacity bounded by:
    /// 1. `maxBytes` (caller's read buffer size),
    /// 2. `stream.peerSendCredit` (peer's per-stream receive window),
    /// 3. `limits.maxPairInFlightBytes - pairUnackedPeerBytes` (unified pair byte budget), and
    /// 4. `limits.maxPairInFlightMessages - pairInFlightMessages` (unified pair message-count budget).
    ///
    /// Suspends cleanly until capacity is available. Returns `0` if the stream closes,
    /// the epoch resets, or the calling task is cancelled.
    public func acquireSendPermit(streamID: UInt32, maxBytes: Int, expectedEpoch: UUID) async -> Int {
        guard maxBytes > 0, epoch == expectedEpoch else { return 0 }
        if let granted = tryReservePermit(streamID: streamID, maxBytes: maxBytes, expectedEpoch: expectedEpoch) {
            return granted
        }
        guard let state = streams[streamID], state.phase == .open else {
            return 0
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: 0)
                    return
                }
                if let granted = tryReservePermit(streamID: streamID, maxBytes: maxBytes, expectedEpoch: expectedEpoch) {
                    continuation.resume(returning: granted)
                    return
                }
                guard epoch == expectedEpoch, let current = streams[streamID], current.phase == .open else {
                    continuation.resume(returning: 0)
                    return
                }
                waiters.append(PermitWaiter(
                    id: waiterID,
                    streamID: streamID,
                    maxBytes: maxBytes,
                    expectedEpoch: expectedEpoch,
                    reserve: true,
                    continuation: continuation
                ))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    /// Releases an unused permit when the subsequent socket read hit EOF/error/cancellation.
    public func cancelUnusedPermit(streamID: UInt32, reservedBytes: Int, expectedEpoch: UUID) {
        guard epoch == expectedEpoch, reservedBytes > 0, var state = streams[streamID] else { return }
        let release = min(reservedBytes, state.unackedPeerBytes)
        state.unackedPeerBytes -= release
        state.peerSendCredit = min(limits.defaultStreamWindowBytes, state.peerSendCredit + release)
        pairUnackedPeerBytes = max(0, pairUnackedPeerBytes - release)
        if state.inFlightMessages > 0 {
            state.inFlightMessages -= 1
            pairInFlightMessages = max(0, pairInFlightMessages - 1)
        }
        streams[streamID] = state
        wakeEligibleWaiters()
    }

    /// Returns the difference `reservedBytes - actualBytes` when a TCP read yields fewer bytes than reserved.
    public func returnUnusedBytes(streamID: UInt32, unusedBytes: Int, expectedEpoch: UUID) {
        guard epoch == expectedEpoch, unusedBytes > 0, var state = streams[streamID] else { return }
        let release = min(unusedBytes, state.unackedPeerBytes)
        state.unackedPeerBytes -= release
        state.peerSendCredit = min(limits.defaultStreamWindowBytes, state.peerSendCredit + release)
        pairUnackedPeerBytes = max(0, pairUnackedPeerBytes - release)
        streams[streamID] = state
        wakeEligibleWaiters()
    }

    /// Records completion of local `RelayPeerTransport` forwarding for one outbound data frame.
    public func didCompleteForwarding(streamID: UInt32, bytes: Int, succeeded: Bool, expectedEpoch: UUID) {
        guard epoch == expectedEpoch, var state = streams[streamID] else { return }
        if state.inFlightMessages > 0 {
            state.inFlightMessages -= 1
            pairInFlightMessages = max(0, pairInFlightMessages - 1)
        }
        if succeeded {
            totalBytesSent += UInt64(max(0, bytes))
        } else if bytes > 0 {
            let release = min(bytes, state.unackedPeerBytes)
            state.unackedPeerBytes -= release
            state.peerSendCredit = min(limits.defaultStreamWindowBytes, state.peerSendCredit + release)
            pairUnackedPeerBytes = max(0, pairUnackedPeerBytes - release)
        }
        streams[streamID] = state
        wakeEligibleWaiters()
    }

    /// Applies an inbound `windowUpdate` from the peer, releasing both per-stream and pair-wide byte budgets.
    public func receiveWindowUpdate(streamID: UInt32, deltaBytes: Int, expectedEpoch: UUID) {
        guard epoch == expectedEpoch, deltaBytes > 0, var state = streams[streamID] else { return }
        let release = min(deltaBytes, state.unackedPeerBytes)
        state.unackedPeerBytes -= release
        pairUnackedPeerBytes = max(0, pairUnackedPeerBytes - release)
        state.peerSendCredit = min(limits.defaultStreamWindowBytes, state.peerSendCredit + deltaBytes)
        streams[streamID] = state
        wakeEligibleWaiters()
    }

    /// Accounts for inbound bytes written to the local TCP socket.
    /// Returns a coalesced delta to send via `windowUpdate` once threshold is reached.
    public func recordLocalWriteCompleted(streamID: UInt32, bytes: Int, expectedEpoch: UUID) -> Int? {
        guard epoch == expectedEpoch, bytes > 0, var state = streams[streamID] else { return nil }
        totalBytesReceived += UInt64(bytes)
        state.pendingLocalConsumedBytes += bytes
        if state.pendingLocalConsumedBytes >= limits.windowUpdateThresholdBytes {
            let delta = state.pendingLocalConsumedBytes
            state.pendingLocalConsumedBytes = 0
            streams[streamID] = state
            return delta
        }
        streams[streamID] = state
        return nil
    }

    /// Flushes any sub-threshold local consumed bytes for an idle stream so multiple
    /// low-traffic long-lived streams cannot pin pair-wide send credit indefinitely.
    public func flushLocalConsumedBytes(streamID: UInt32, expectedEpoch: UUID) -> Int? {
        guard epoch == expectedEpoch, var state = streams[streamID], state.pendingLocalConsumedBytes > 0 else {
            return nil
        }
        let delta = state.pendingLocalConsumedBytes
        state.pendingLocalConsumedBytes = 0
        streams[streamID] = state
        return delta
    }

    /// Closes one stream, releasing its budgets immediately and waking other streams blocked on the pair budget.
    /// Guarded by `expectedEpoch` so a stale task from an older Relay epoch can never close a new epoch's stream
    /// that reused the same numeric `streamID` (Review #5).
    public func closeStream(_ streamID: UInt32, expectedEpoch: UUID) {
        guard epoch == expectedEpoch else { return }
        guard let removed = streams.removeValue(forKey: streamID) else { return }
        pairUnackedPeerBytes = max(0, pairUnackedPeerBytes - removed.unackedPeerBytes)
        pairInFlightMessages = max(0, pairInFlightMessages - removed.inFlightMessages)

        var remaining: [PermitWaiter] = []
        remaining.reserveCapacity(waiters.count)
        for waiter in waiters {
            if waiter.streamID == streamID {
                waiter.continuation.resume(returning: 0)
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
        wakeEligibleWaiters()
    }

    /// Advances epoch, clears all streams/budgets, and wakes every waiting reader with `0`.
    @discardableResult
    public func reset(newEpoch: UUID = UUID()) -> [UInt32] {
        let activeIDs = Array(streams.keys)
        epoch = newEpoch
        streams.removeAll()
        pendingDrainAdmissions.removeAll()
        pairUnackedPeerBytes = 0
        pairInFlightMessages = 0
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.continuation.resume(returning: 0)
        }
        return activeIDs
    }

    // MARK: - Private

    private func clampInitialWindow(_ value: Int) -> Int {
        min(limits.defaultStreamWindowBytes, max(1, value))
    }

    private func tryPeekReadWindow(streamID: UInt32, maxBytes: Int, expectedEpoch: UUID) -> Int? {
        guard epoch == expectedEpoch, let state = streams[streamID], state.phase == .open else {
            return nil
        }
        let pairByteAvail = limits.maxPairInFlightBytes - pairUnackedPeerBytes
        let pairMsgAvail = limits.maxPairInFlightMessages - pairInFlightMessages
        guard state.peerSendCredit > 0, pairByteAvail > 0, pairMsgAvail > 0 else {
            return nil
        }
        let limit = min(maxBytes, state.peerSendCredit)
        return limit > 0 ? limit : nil
    }

    private func tryReservePermit(streamID: UInt32, maxBytes: Int, expectedEpoch: UUID) -> Int? {
        guard epoch == expectedEpoch, var state = streams[streamID], state.phase == .open else {
            return nil
        }
        let pairByteAvail = limits.maxPairInFlightBytes - pairUnackedPeerBytes
        let pairMsgAvail = limits.maxPairInFlightMessages - pairInFlightMessages
        guard state.peerSendCredit > 0, pairByteAvail > 0, pairMsgAvail > 0 else {
            return nil
        }
        let granted = min(maxBytes, state.peerSendCredit, pairByteAvail)
        guard granted > 0 else { return nil }
        state.peerSendCredit -= granted
        state.unackedPeerBytes += granted
        state.inFlightMessages += 1
        streams[streamID] = state
        pairUnackedPeerBytes += granted
        pairInFlightMessages += 1
        return granted
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: 0)
    }

    /// Round-robin wake across paused streams so one busy stream never starves others.
    /// Wakes send-permit waiters ahead of idle read-window waiters so already-read buffers drain first.
    private func wakeEligibleWaiters() {
        guard !waiters.isEmpty else { return }
        for reservePass in [true, false] {
            var index = 0
            while index < waiters.count {
                let waiter = waiters[index]
                if waiter.expectedEpoch != epoch || streams[waiter.streamID] == nil {
                    waiters.remove(at: index)
                    waiter.continuation.resume(returning: 0)
                    continue
                }
                guard waiter.reserve == reservePass else {
                    index += 1
                    continue
                }
                let granted: Int? = if reservePass {
                    tryReservePermit(
                        streamID: waiter.streamID,
                        maxBytes: waiter.maxBytes,
                        expectedEpoch: waiter.expectedEpoch
                    )
                } else {
                    tryPeekReadWindow(
                        streamID: waiter.streamID,
                        maxBytes: waiter.maxBytes,
                        expectedEpoch: waiter.expectedEpoch
                    )
                }
                if let granted {
                    waiters.remove(at: index)
                    waiter.continuation.resume(returning: granted)
                    continue
                }
                index += 1
            }
        }
    }
}

/// Non-blocking bounded FIFO channel used to decouple WebSocket receive loops
/// (`HostTerminalConnection` / `ViewerRelayClient`) from egress gateway/mux execution.
///
/// Overflow returns `false` instead of silently dropping a mid-stream TCP chunk,
/// allowing the caller to fail closed and reset the tunnel cleanly.
final public class EgressInboundChannel<Element: Sendable>: Sendable {
    private let continuation: AsyncStream<Element>.Continuation
    public let stream: AsyncStream<Element>

    public init(capacity: Int = EgressLimits.maxInboundQueuedMessages) {
        var captured: AsyncStream<Element>.Continuation!
        self.stream = AsyncStream<Element>(bufferingPolicy: .bufferingOldest(max(1, capacity))) { cont in
            captured = cont
        }
        self.continuation = captured
    }

    @discardableResult
    public func enqueue(_ element: Element) -> Bool {
        switch continuation.yield(element) {
        case .enqueued:
            true
        case .dropped,
             .terminated:
            false
        @unknown default:
            false
        }
    }

    public func finish() {
        continuation.finish()
    }
}

/// Cancellation-safe bounded concurrency gate for pacing per-pairing control sends
/// (`.open` / `.openAck`) so 256 concurrent streams cannot saturate `RelayPeerTransport`'s
/// 224-job normal queue and starve active `.data` streams (Review #1).
public actor EgressConcurrencyGate {
    private struct Waiter {
        package let id: UUID
        package let continuation: CheckedContinuation<Bool, Never>
    }

    private let limit: Int
    private var inFlight = 0
    private var waiters: [Waiter] = []

    public init(limit: Int) {
        self.limit = max(1, limit)
    }

    public func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if inFlight < limit {
            inFlight += 1
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                if inFlight < limit {
                    inFlight += 1
                    continuation.resume(returning: true)
                    return
                }
                waiters.append(Waiter(id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    public func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        inFlight = max(0, inFlight - 1)
    }

    /// Executes `operation` while holding one concurrency slot, returning `nil` if the
    /// calling task was cancelled before acquiring the slot.
    public nonisolated func withPermit<T: Sendable>(_ operation: () async -> T) async -> T? {
        guard await acquire() else { return nil }
        if Task.isCancelled {
            await release()
            return nil
        }
        let result = await operation()
        await release()
        return result
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }
}

/// Fair round-robin ordering for per-stream control batches (`.windowUpdate` / `.close`).
/// Starts strictly after `lastServicedID` and wraps around to the lowest stream IDs so
/// continuously active low-numbered streams can never starve higher-numbered streams (Review #3②).
public enum EgressControlScheduler {
    public static func roundRobinStreamIDs<S: Sequence>(
        _ streamIDs: S,
        after lastServicedID: UInt32
    ) -> [UInt32] where S.Element == UInt32 {
        let sorted = streamIDs.sorted()
        guard let splitIndex = sorted.firstIndex(where: { $0 > lastServicedID }), splitIndex > 0 else {
            return sorted
        }
        var rotated: [UInt32] = []
        rotated.reserveCapacity(sorted.count)
        rotated.append(contentsOf: sorted[splitIndex...])
        rotated.append(contentsOf: sorted[..<splitIndex])
        return rotated
    }
}
