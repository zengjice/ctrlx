import Foundation

/// One fair queue per account, shared by both directions and every pairing.
/// Frames prepay all bytes, but yield after each 50 ms slice so a small request
/// on another connection need not wait for a whole large frame. No idle burst.
actor RelayAccountRateLimiter {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct Queue {
        var active: UUID
        var waiting: [Waiter] = []
    }

    private var queues: [String: Queue] = [:]

    func wait(
        account: String,
        bytes: Int,
        rate: @Sendable () async throws -> Int64
    ) async throws {
        guard bytes > 0 else { return }
        var remaining = Double(bytes)
        var bitsPerSecond: Int64 = 0
        var refreshAt = ContinuousClock.now
        while remaining > 0 {
            try await turn(account: account) {
                let clock = ContinuousClock()
                if clock.now >= refreshAt {
                    bitsPerSecond = try await rate()
                    refreshAt = clock.now + .seconds(1)
                }
                guard bitsPerSecond > 0 else { throw RelaySQLite.Failure(description: "Invalid account rate limit") }
                let bytesPerSecond = Double(bitsPerSecond) / 8
                let interval = min(remaining / bytesPerSecond, 0.05)
                let started = clock.now
                try await clock.sleep(for: .seconds(interval))
                let elapsed = started.duration(to: clock.now).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1E18
                remaining -= min(seconds, 0.05) * bytesPerSecond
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
        } else {
            let next = queue.waiting.removeFirst()
            queue.active = next.id
            queues[account] = queue
            next.continuation.resume()
        }
    }
}
