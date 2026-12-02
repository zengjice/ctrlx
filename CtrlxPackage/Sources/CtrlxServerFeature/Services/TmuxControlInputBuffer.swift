import Foundation
import os.lock

/// Coalesce reads already waiting for the ordered parser; never discard terminal bytes.
final class TmuxControlInputBuffer: Sendable {
    private struct Input {
        let data: Data
        let sample: HostPerformanceMetrics.Sample?
    }

    private let pending = OSAllocatedUnfairLock(initialState: [Input]())
    private let streamID: UUID
    private let metrics: HostPerformanceMetrics
    private let maximumBytes: Int
    private let maximumChunks: Int

    init(streamID: UUID, metrics: HostPerformanceMetrics, maximumBytes: Int = 64 * 1_024, maximumChunks: Int = 64) {
        precondition(maximumBytes > 0 && maximumChunks > 0)
        self.streamID = streamID
        self.metrics = metrics
        self.maximumBytes = maximumBytes
        self.maximumChunks = maximumChunks
    }

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        pending.withLock {
            $0.append(Input(data: data, sample: metrics.enqueue(streamID, bytes: data.count)))
        }
    }

    func takeBatch() -> Data? {
        let inputs: [Input] = pending.withLock { pending in
            var count = 0
            var bytes = 0
            for input in pending {
                // A single OS read may exceed the budget; consume it intact.
                if count > 0, count >= maximumChunks || bytes + input.data.count > maximumBytes {
                    break
                }
                count += 1
                bytes += input.data.count
            }
            let inputs = Array(pending.prefix(count))
            pending.removeFirst(count)
            return inputs
        }
        guard !inputs.isEmpty else { return nil }
        var data = Data()
        for input in inputs {
            metrics.dequeue(streamID, bytes: input.data.count, sample: input.sample)
            data.append(input.data)
        }
        return data
    }
}
