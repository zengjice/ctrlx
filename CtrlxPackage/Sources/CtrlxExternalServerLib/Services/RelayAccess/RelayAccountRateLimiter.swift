import Foundation

/// One fair queue per account, shared by both directions and every pairing.
/// Uses a bounded token bucket (`min(64 KiB, 50 ms × rate)`) starting empty
/// (no initial burst) and yields after each 50 ms slice so a small request on
/// another connection never waits behind a large frame, while retaining timer
/// overshoot up to the burst cap so high-rate streams avoid micro-sleep loss.
actor RelayAccountRateLimiter {
    struct RateSample: Sendable {
        let bitsPerSecond: Int64
        let expiresAt: ContinuousClock.Instant
    }

    static let maximumBurstBytes: Double = 64 * 1_024
    static let maximumSliceSeconds = 0.05
    static let rateCacheTTL: Duration = .seconds(1)

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct Queue {
        var active: UUID
        var waiting: [Waiter] = []
    }

    private struct Bucket {
        var tokens: Double = 0
        var lastRefillAt: ContinuousClock.Instant
        var rateGeneration: UInt64 = 0
    }

    private var queues: [String: Queue] = [:]
    private var buckets: [String: Bucket] = [:]

    func invalidate(account: String) {
        if var bucket = buckets[account] {
            bucket.rateGeneration &+= 1
            buckets[account] = bucket
        }
    }

    func invalidateAll() {
        for key in buckets.keys {
            buckets[key]?.rateGeneration &+= 1
        }
    }

    func wait(
        account: String,
        bytes: Int,
        rate: @Sendable () async throws -> Int64
    ) async throws {
        try await wait(account: account, bytes: bytes, initialRate: nil) {
            try RateSample(bitsPerSecond: await rate(), expiresAt: ContinuousClock.now + Self.rateCacheTTL)
        }
    }

    func wait(
        account: String,
        bytes: Int,
        initialRate: RateSample?,
        rate: @Sendable () async throws -> RateSample
    ) async throws {
        guard bytes > 0 else { return }
        var remaining = Double(bytes)
        var callRate: Int64 = initialRate?.bitsPerSecond ?? 0
        var callRefreshAt: ContinuousClock.Instant = initialRate?.expiresAt ?? ContinuousClock.now
        var seenGeneration: UInt64?
        while remaining > 0 {
            try await turn(account: account) {
                let clock = ContinuousClock()
                let now = clock.now
                let currentGeneration = self.buckets[account]?.rateGeneration ?? 0
                if seenGeneration == nil, initialRate != nil {
                    seenGeneration = currentGeneration
                }
                let invalidated = seenGeneration.map { $0 != currentGeneration } ?? false
                if now >= callRefreshAt || callRate <= 0 || invalidated {
                    let sample = try await rate()
                    callRate = sample.bitsPerSecond
                    callRefreshAt = sample.expiresAt
                    seenGeneration = self.buckets[account]?.rateGeneration ?? currentGeneration
                }
                let bitsPerSecond = callRate
                guard bitsPerSecond > 0 else { throw RelaySQLite.Failure(description: "Invalid account rate limit") }

                let bytesPerSecond = Double(bitsPerSecond) / 8.0
                let burstCap = min(Self.maximumBurstBytes, Self.maximumSliceSeconds * bytesPerSecond)
                let refillNow = clock.now
                var bucket = self.buckets[account] ?? Bucket(lastRefillAt: refillNow)
                let elapsed = Self.seconds(from: bucket.lastRefillAt, to: refillNow)
                if elapsed > 0 {
                    bucket.tokens = min(burstCap, bucket.tokens + elapsed * bytesPerSecond)
                    bucket.lastRefillAt = refillNow
                } else if bucket.tokens > burstCap {
                    bucket.tokens = burstCap
                }

                let immediate = min(remaining, max(0.0, bucket.tokens))
                if immediate > 0 {
                    bucket.tokens -= immediate
                    remaining -= immediate
                }
                if remaining <= 0 {
                    self.buckets[account] = bucket
                    return
                }

                let sliceSeconds = min(remaining / bytesPerSecond, Self.maximumSliceSeconds)
                let started = clock.now
                bucket.lastRefillAt = started
                self.buckets[account] = bucket
                try await clock.sleep(for: .seconds(sliceSeconds))
                let wokeAt = clock.now
                let sleptSeconds = Self.seconds(from: started, to: wokeAt)
                let earned = sleptSeconds * bytesPerSecond
                var updated = self.buckets[account] ?? Bucket(lastRefillAt: wokeAt)
                let applied = min(remaining, earned)
                remaining -= applied
                let surplus = max(0.0, earned - applied)
                updated.tokens = min(burstCap, updated.tokens + surplus)
                updated.lastRefillAt = wokeAt
                self.buckets[account] = updated
            }
        }
        try Task.checkCancellation()
    }

    private func turn(account: String, operation: () async throws -> Void) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if queues[account] != nil {
                    queues[account]?.waiting.append(Waiter(id: id, continuation: continuation))
                } else {
                    queues[account] = Queue(active: id)
                    continuation.resume()
                }
            }
        } onCancel: {
            Task { await self.cancel(account: account, id: id) }
        }
        defer { release(account: account, id: id) }
        try Task.checkCancellation()
        try await operation()
        try Task.checkCancellation()
    }

    private func cancel(account: String, id: UUID) {
        guard
            let index = queues[account]?.waiting.firstIndex(where: { $0.id == id }),
            let waiter = queues[account]?.waiting.remove(at: index) else { return }
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func release(account: String, id: UUID) {
        guard var queue = queues[account], queue.active == id else { return }
        if queue.waiting.isEmpty {
            queues[account] = nil
            pruneBucketsIfNeeded()
        } else {
            let next = queue.waiting.removeFirst()
            queue.active = next.id
            queues[account] = queue
            next.continuation.resume()
        }
    }

    private func pruneBucketsIfNeeded() {
        guard buckets.count > 4_096 else { return }
        let cutoff = ContinuousClock.now - .seconds(60)
        buckets = buckets.filter { key, bucket in
            queues[key] != nil || bucket.lastRefillAt > cutoff
        }
    }

    private static func seconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Double {
        let components = start.duration(to: end).components
        return max(0.0, Double(components.seconds) + Double(components.attoseconds) / 1E18)
    }
}
