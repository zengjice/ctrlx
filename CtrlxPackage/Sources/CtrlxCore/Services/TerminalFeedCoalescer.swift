import Foundation

/// Coalesces terminal bytes until the next MainActor turn and feeds SwiftTerm
/// with a bounded amount of work before yielding again.
///
/// When `minimumFlushInterval` is positive (local Mac terminal), steady bulk
/// output is coalesced across display-frame intervals while the first chunk
/// after idle, small bursts, interactive input, and high-backlog surges bypass
/// frame waiting so typing stays immediate and backpressure avoids resyncs.
@MainActor
final public class TerminalFeedCoalescer {
    private let id: String
    private let maximumFeedBytes: Int
    private let prioritizedFeedBytes: Int
    private let maximumTurnDuration: Duration
    private let minimumFlushInterval: Duration
    private let earlyDrainByteThreshold: Int
    private let immediateBurstBytes: Int
    private let metrics: TerminalTransportMetrics
    private let shouldPrioritizeInput: @MainActor () -> Bool
    private let now: @MainActor () -> ContinuousClock.Instant
    private let sleep: @MainActor (Duration) async throws -> Void
    private let feed: @MainActor (Data) -> Void

    private var chunks: [Data] = []
    private var headIndex = 0
    private var headOffset = 0
    private var pendingBytes = 0
    private var drainTask: Task<Void, Never>?
    private var sleepTask: Task<Void, Error>?
    private var drainToken: UUID?
    private var explicitDrainID: UUID?
    private var invalidationGeneration: UInt64 = 0
    private var flushGeneration: UInt64 = 0
    private var frameWindowStart: ContinuousClock.Instant?
    private var frameWindowBytes = 0
    private var nextFrameFlushAt: ContinuousClock.Instant?

    /// Creates a feed coalescer.
    ///
    /// A zero `maximumTurnDuration` preserves the original one-batch-per-turn
    /// behavior. Local terminals use a short time slice for bulk throughput and
    /// an optional `minimumFlushInterval` for frame-paced bulk coalescing.
    public init(
        id: String,
        maximumFeedBytes: Int = 32_768,
        prioritizedFeedBytes: Int = 4_096,
        maximumTurnDuration: Duration = .zero,
        minimumFlushInterval: Duration = .zero,
        earlyDrainByteThreshold: Int = .max,
        metrics: TerminalTransportMetrics = .shared,
        shouldPrioritizeInput: @escaping @MainActor () -> Bool = { false },
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        feed: @escaping @MainActor (Data) -> Void
    ) {
        precondition(maximumFeedBytes > 0)
        precondition(prioritizedFeedBytes > 0)
        precondition(maximumTurnDuration >= .zero)
        precondition(minimumFlushInterval >= .zero)
        precondition(earlyDrainByteThreshold > 0)
        self.id = id
        self.maximumFeedBytes = maximumFeedBytes
        self.prioritizedFeedBytes = min(prioritizedFeedBytes, maximumFeedBytes)
        self.maximumTurnDuration = maximumTurnDuration
        self.minimumFlushInterval = minimumFlushInterval
        self.earlyDrainByteThreshold = earlyDrainByteThreshold
        self.immediateBurstBytes = min(self.prioritizedFeedBytes, 1_024)
        self.metrics = metrics
        self.shouldPrioritizeInput = shouldPrioritizeInput
        self.now = now
        self.sleep = sleep
        self.feed = feed
    }

    public var queuedBytes: Int {
        pendingBytes
    }

    public func enqueue(_ data: Data) {
        guard !data.isEmpty else { return }
        chunks.append(data)
        pendingBytes += data.count
        recordQueue()
        if shouldWakeImmediately {
            cancelFrameWaitIfNeeded()
        }
        scheduleDrainIfNeeded()
    }

    /// Wakes a sleeping frame-pacing wait and resets the active frame deadline
    /// so interactive echoes arriving after input acknowledgment never wait an
    /// extra frame.
    public func wakeForPendingInput() {
        cancelFrameWaitIfNeeded()
        resetFrameWindow()
    }

    /// Drops bytes belonging to an obsolete terminal state before a snapshot reset.
    public func discardPending() {
        invalidationGeneration &+= 1
        explicitDrainID = nil
        cancelFrameWaitIfNeeded()
        drainTask?.cancel()
        drainTask = nil
        drainToken = nil
        resetFrameWindow()
        chunks.removeAll(keepingCapacity: true)
        headIndex = 0
        headOffset = 0
        pendingBytes = 0
        recordQueue()
    }

    /// Replaces all queued incremental data with an authoritative snapshot.
    /// The reset and feed are synchronous on MainActor so later increments cannot
    /// overtake the snapshot.
    public func replace(with data: Data, reset: @MainActor () -> Void) {
        discardPending()
        reset()
        feedNow(data)
    }

    /// Deterministic synchronous drain used by resize boundaries and focused tests.
    public func flushPendingNow() {
        flushGeneration &+= 1
        explicitDrainID = nil
        cancelFrameWaitIfNeeded()
        drainTask?.cancel()
        drainTask = nil
        drainToken = nil
        resetFrameWindow()
        while let data = takeNextBatch(byteLimit: currentFeedByteLimit) {
            feedNow(data)
        }
    }

    /// Drains queued bytes asynchronously without frame-pacing sleeps while
    /// preserving `maximumFeedBytes` and `maximumTurnDuration` MainActor slices.
    ///
    /// Pass `maxBytes` when draining up to a state boundary while live output
    /// may continue arriving concurrently. Returns `true` if the requested
    /// bytes drained to completion (including via synchronous `flushPendingNow()`
    /// under the same non-invalidated state) without cancellation; returns
    /// `false` if cancelled, superseded by `discardPending()` / `replace()`,
    /// or preempted by a newer `drainPendingInSlices()` call.
    @discardableResult
    public func drainPendingInSlices(maxBytes: Int? = nil) async -> Bool {
        guard pendingBytes > 0 else { return !Task.isCancelled }
        let targetBytes = min(maxBytes ?? pendingBytes, pendingBytes)
        guard targetBytes > 0 else { return !Task.isCancelled }

        cancelFrameWaitIfNeeded()
        drainTask?.cancel()
        drainTask = nil
        drainToken = nil
        resetFrameWindow()

        let startInvalidationGeneration = invalidationGeneration
        let startFlushGeneration = flushGeneration
        let drainID = UUID()
        explicitDrainID = drainID
        defer {
            if explicitDrainID == drainID {
                explicitDrainID = nil
            }
            if invalidationGeneration == startInvalidationGeneration, flushGeneration == startFlushGeneration {
                resetFrameWindow()
            }
            if pendingBytes > 0 {
                scheduleDrainIfNeeded()
            }
        }

        var remaining = targetBytes
        var turnStartedAt = now()

        while
            remaining > 0, pendingBytes > 0, !Task.isCancelled,
            invalidationGeneration == startInvalidationGeneration,
            explicitDrainID == drainID {
            let batchLimit = min(currentFeedByteLimit, remaining)
            guard let data = takeNextBatch(byteLimit: batchLimit) else { break }
            feedNow(data)
            remaining -= data.count

            guard remaining > 0, pendingBytes > 0 else { break }
            let afterFeed = now()
            let inputIsWaiting = shouldPrioritizeInput()
            let turnExpired = maximumTurnDuration == .zero
                || turnStartedAt.duration(to: afterFeed) >= maximumTurnDuration
            if inputIsWaiting || turnExpired {
                await Task.yield()
                guard !Task.isCancelled, invalidationGeneration == startInvalidationGeneration else {
                    return false
                }
                if flushGeneration != startFlushGeneration {
                    return true
                }
                guard explicitDrainID == drainID else {
                    return false
                }
                turnStartedAt = now()
            }
        }

        guard !Task.isCancelled, invalidationGeneration == startInvalidationGeneration else {
            return false
        }
        return explicitDrainID == drainID || flushGeneration != startFlushGeneration
    }

    private var shouldWakeImmediately: Bool {
        shouldPrioritizeInput() || pendingBytes >= earlyDrainByteThreshold
    }

    private func resetFrameWindow() {
        frameWindowStart = nil
        frameWindowBytes = 0
        nextFrameFlushAt = nil
    }

    private func remainingFrameWait(at currentTime: ContinuousClock.Instant) -> Duration? {
        guard minimumFlushInterval > .zero, !shouldWakeImmediately else { return nil }
        guard let nextFrameFlushAt, currentTime < nextFrameFlushAt else { return nil }
        return currentTime.duration(to: nextFrameFlushAt)
    }

    private func beginFrameWindowIfExpired(at currentTime: ContinuousClock.Instant) {
        guard minimumFlushInterval > .zero else { return }
        if let start = frameWindowStart, start.duration(to: currentTime) < minimumFlushInterval {
            return
        }
        frameWindowStart = currentTime
        frameWindowBytes = 0
        nextFrameFlushAt = nil
    }

    private func recordDeliveredBytes(
        _ byteCount: Int,
        turnStartedAt: ContinuousClock.Instant,
        turnExpiredWithBacklog: Bool
    ) {
        guard minimumFlushInterval > .zero else { return }
        if shouldPrioritizeInput() {
            resetFrameWindow()
            return
        }
        if frameWindowStart == nil {
            frameWindowStart = turnStartedAt
            frameWindowBytes = 0
        }
        frameWindowBytes += byteCount
        if turnExpiredWithBacklog || frameWindowBytes >= immediateBurstBytes {
            let start = frameWindowStart ?? turnStartedAt
            nextFrameFlushAt = start.advanced(by: minimumFlushInterval)
        }
    }

    private func waitForNextFrame(_ duration: Duration) async {
        guard duration > .zero else { return }
        let sleep = self.sleep
        let task = Task { @MainActor in
            try await sleep(duration)
        }
        sleepTask = task
        defer {
            if sleepTask == task {
                sleepTask = nil
            }
        }
        _ = try? await task.value
    }

    private func cancelFrameWaitIfNeeded() {
        sleepTask?.cancel()
        sleepTask = nil
    }

    private func scheduleDrainIfNeeded() {
        guard drainTask == nil, explicitDrainID == nil else { return }
        let token = UUID()
        drainToken = token
        drainTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, self.drainToken == token else { return }

            if let wait = self.remainingFrameWait(at: self.now()) {
                await self.waitForNextFrame(wait)
                guard !Task.isCancelled, self.drainToken == token else { return }
            }

            var turnStartedAt = self.now()
            self.beginFrameWindowIfExpired(at: turnStartedAt)

            while
                !Task.isCancelled,
                self.drainToken == token,
                let data = self.takeNextBatch(byteLimit: self.currentFeedByteLimit) {
                self.feedNow(data)
                let afterFeed = self.now()
                let inputIsWaiting = self.shouldPrioritizeInput()
                let backlogHigh = self.pendingBytes >= self.earlyDrainByteThreshold
                let turnExpired = self.maximumTurnDuration == .zero
                    || turnStartedAt.duration(to: afterFeed) >= self.maximumTurnDuration

                self.recordDeliveredBytes(
                    data.count,
                    turnStartedAt: turnStartedAt,
                    turnExpiredWithBacklog: self.pendingBytes > 0 && turnExpired
                )

                guard self.pendingBytes > 0 else { break }

                if inputIsWaiting || backlogHigh {
                    if inputIsWaiting || turnExpired {
                        await Task.yield()
                        guard !Task.isCancelled, self.drainToken == token else { return }
                        turnStartedAt = self.now()
                    }
                } else if turnExpired {
                    if let wait = self.remainingFrameWait(at: afterFeed) {
                        await self.waitForNextFrame(wait)
                        guard !Task.isCancelled, self.drainToken == token else { return }
                    } else {
                        await Task.yield()
                        guard !Task.isCancelled, self.drainToken == token else { return }
                    }
                    turnStartedAt = self.now()
                    self.beginFrameWindowIfExpired(at: turnStartedAt)
                }
            }

            guard self.drainToken == token else { return }
            self.drainTask = nil
            self.drainToken = nil
            if self.pendingBytes > 0 {
                self.scheduleDrainIfNeeded()
            }
        }
    }

    private var currentFeedByteLimit: Int {
        shouldPrioritizeInput() ? prioritizedFeedBytes : maximumFeedBytes
    }

    private func takeNextBatch(byteLimit: Int) -> Data? {
        guard pendingBytes > 0 else { return nil }
        let byteCount = min(byteLimit, pendingBytes)
        var result = Data()
        result.reserveCapacity(byteCount)

        while result.count < byteCount, headIndex < chunks.count {
            let chunk = chunks[headIndex]
            let available = chunk.count - headOffset
            let consumed = min(available, byteCount - result.count)
            let start = chunk.index(chunk.startIndex, offsetBy: headOffset)
            let end = chunk.index(start, offsetBy: consumed)
            result.append(contentsOf: chunk[start..<end])
            headOffset += consumed

            if headOffset == chunk.count {
                headIndex += 1
                headOffset = 0
            }
        }

        pendingBytes -= result.count
        compactConsumedChunks()
        recordQueue()
        return result
    }

    private func compactConsumedChunks() {
        if headIndex == chunks.count {
            chunks.removeAll(keepingCapacity: true)
            headIndex = 0
        } else if headIndex >= 32 {
            chunks.removeFirst(headIndex)
            headIndex = 0
        }
    }

    private func feedNow(_ data: Data) {
        guard !data.isEmpty else { return }
        let start = now()
        feed(data)
        metrics.recordDuration(.terminalFeed, since: start)
    }

    private func recordQueue() {
        metrics.recordQueue(
            .terminalFeed,
            id: id,
            depth: chunks.count - headIndex,
            bytes: pendingBytes
        )
    }
}
