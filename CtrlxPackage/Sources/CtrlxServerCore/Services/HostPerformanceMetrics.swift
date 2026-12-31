import Foundation
import os.lock
import OSLog

/// Content-free, debug-only measurements before the terminal stream's downstream queues.
final package class HostPerformanceMetrics: Sendable {
    package enum Kind: String, CaseIterable, Sendable {
        case controlIngressWait
        case outputRuntimeWait
        case localDisplayMainActorWait
        case localDisplayCallback
        case outputCallback
        case responseRuntimeWait
        case windowGrouping
        case sessionGrouping
    }

    package struct Sample: Sendable {
        package let generation: UInt64
        package let start: ContinuousClock.Instant
    }

    package struct Timing: Sendable {
        package var count = 0
        package var totalMicroseconds: Int64 = 0
        package var maximumMicroseconds: Int64 = 0
    }

    package struct Report: Sendable {
        package let queuedChunks: Int
        package let queuedBytes: Int
        package let maximumQueuedChunks: Int
        package let maximumQueuedBytes: Int
        package let timings: [Kind: Timing]
    }

    private struct Queue: Sendable {
        package var chunks = 0
        package var bytes = 0
    }

    private struct State: Sendable {
        package var enabled = false
        package var generation: UInt64 = 0
        package var streams: [UUID: Queue] = [:]
        package var timings: [Kind: Timing] = [:]
        package var maximumQueuedChunks = 0
        package var maximumQueuedBytes = 0
        package var nextReport = ContinuousClock.now

        package var report: Report {
            Report(
                queuedChunks: streams.values.reduce(0) { $0 + $1.chunks },
                queuedBytes: streams.values.reduce(0) { $0 + $1.bytes },
                maximumQueuedChunks: maximumQueuedChunks, maximumQueuedBytes: maximumQueuedBytes,
                timings: timings
            )
        }

        package mutating func record(_ kind: Kind, since sample: Sample, now: ContinuousClock.Instant) {
            let elapsed = (now - sample.start).components
            let microseconds = max(0, elapsed.seconds * 1_000_000 + elapsed.attoseconds / 1_000_000_000_000)
            var timing = timings[kind] ?? Timing()
            timing.count += 1
            timing.totalMicroseconds += microseconds
            timing.maximumMicroseconds = max(timing.maximumMicroseconds, microseconds)
            timings[kind] = timing
        }
    }

    package static let shared = HostPerformanceMetrics()
    private static let logger = Logger(subsystem: "com.jicezeng.ctrlx", category: "host-performance")
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let interval: Duration
    private let emit: @Sendable (Report) -> Void

    package init(interval: Duration = .seconds(10), emit: @escaping @Sendable (Report) -> Void = { report in
        let timings = Kind.allCases.map { kind in
            let value = report.timings[kind] ?? Timing()
            return "\(kind.rawValue)=\(value.count)/\(value.totalMicroseconds)us,max:\(value.maximumMicroseconds)us"
        }.joined(separator: ",")
        logger.notice("Host performance: ingress=\(report.queuedChunks)/\(report.queuedBytes)B,max:\(report.maximumQueuedChunks)/\(report.maximumQueuedBytes)B timings=\(timings, privacy: .public)")
    }) {
        self.interval = interval
        self.emit = emit
    }

    package func setEnabled(_ enabled: Bool) {
        state.withLock { state in
            guard state.enabled != enabled else { return }
            state.enabled = enabled
            state.generation &+= 1
            // Keep active stream registrations; old in-flight samples cannot enter the new window.
            for id in state.streams.keys {
                state.streams[id] = Queue()
            }
            state.timings.removeAll()
            state.maximumQueuedBytes = 0
            state.maximumQueuedChunks = 0
            state.nextReport = .now.advanced(by: interval)
        }
    }

    package func begin() -> Sample? {
        state.withLock { $0.enabled ? Sample(generation: $0.generation, start: .now) : nil }
    }

    package func record(_ kind: Kind, since sample: Sample?) {
        guard let sample else { return }
        update { state, now in
            guard state.enabled, state.generation == sample.generation else { return }
            state.record(kind, since: sample, now: now)
        }
    }

    package func openStream(_ id: UUID) {
        state.withLock { $0.streams[id] = Queue() }
    }

    package func closeStream(_ id: UUID) {
        state.withLock { _ = $0.streams.removeValue(forKey: id) }
    }

    package func enqueue(_ id: UUID, bytes: Int) -> Sample? {
        update { state, now in
            guard state.enabled, var queue = state.streams[id] else { return nil }
            queue.chunks += 1
            queue.bytes += bytes
            state.streams[id] = queue
            state.maximumQueuedChunks = max(state.maximumQueuedChunks, state.streams.values.reduce(0) { $0 + $1.chunks })
            state.maximumQueuedBytes = max(state.maximumQueuedBytes, state.streams.values.reduce(0) { $0 + $1.bytes })
            return Sample(generation: state.generation, start: now)
        }
    }

    package func dequeue(_ id: UUID, bytes: Int, sample: Sample?) {
        guard let sample else { return }
        update { state, now in
            guard state.enabled, state.generation == sample.generation, var queue = state.streams[id] else { return }
            queue.chunks -= 1
            queue.bytes -= bytes
            state.streams[id] = queue
            state.record(.controlIngressWait, since: sample, now: now)
        }
    }

    package func snapshot() -> Report {
        state.withLock { $0.report }
    }

    private func update<Result: Sendable>(_ operation: @Sendable (inout State, ContinuousClock.Instant) -> Result) -> Result {
        let now = ContinuousClock.now
        let (result, report) = state.withLock { state -> (Result, Report?) in
            let result = operation(&state, now)
            guard state.enabled, now >= state.nextReport else { return (result, nil) }
            state.nextReport = now.advanced(by: interval)
            let report = state.report
            state.timings.removeAll(keepingCapacity: true)
            state.maximumQueuedBytes = report.queuedBytes
            state.maximumQueuedChunks = report.queuedChunks
            return (result, report)
        }
        if let report {
            emit(report)
        }
        return result
    }
}
