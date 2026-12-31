#if os(macOS)
    import Foundation

    @MainActor
    final package class SimulatorFrameTrace {
        package struct Row: Encodable {
            package let sourceSequence: UInt64?
            package let sequence: UInt64?
            package let sourceAt: Double?
            package let capturedAt: Double?
            package let copyReadyAt: Double?
            package let workerSendingAt: Double?
            package let clientReceivedAt: Double?
            package let clientDecodedAt: Double?
            package let receivedAt: Double
            package let wordHex: String?
            package let copiedWordHex: String?
            package let decodedAt: Double?
            package let decodeMs: Double?
            package let seedBefore: UInt32?
            package let seedAfter: UInt32?
            package let copyDecodedAt: Double?
            package let copyDecodeMs: Double?
        }

        package struct Sample: Encodable {
            package let historyLimit: Int
            package let receivedFrames: Int
            package let droppedRows: Int
            package let rows: [Row]
        }

        private let limit: Int
        private var receivedFrames = 0
        private var rows: [Row] = []

        package init(limit: Int = 6000) { self.limit = limit }

        package func record(metadata: [String: Any], receivedAt: Double, deliveryTiming: [String: NSNumber]? = nil) {
            receivedFrames += 1
            guard rows.count < limit else { return }
            let trace = metadata["sourceFrameTrace"] as? [String: Any] ?? [:]
            rows.append(Row(
                sourceSequence: (metadata["sourceSequence"] as? NSNumber)?.uint64Value,
                sequence: (metadata["sequence"] as? NSNumber)?.uint64Value,
                sourceAt: (metadata["sourceReadyAt"] as? NSNumber)?.doubleValue,
                capturedAt: (metadata["capturedAt"] as? NSNumber)?.doubleValue,
                copyReadyAt: (metadata["copyReadyAt"] as? NSNumber)?.doubleValue,
                workerSendingAt: deliveryTiming?["workerSendingAt"]?.doubleValue,
                clientReceivedAt: deliveryTiming?["clientReceivedAt"]?.doubleValue,
                clientDecodedAt: deliveryTiming?["clientDecodedAt"]?.doubleValue,
                receivedAt: receivedAt,
                wordHex: trace["wordHex"] as? String, copiedWordHex: trace["copiedWordHex"] as? String,
                decodedAt: (trace["decodedAt"] as? NSNumber)?.doubleValue,
                decodeMs: (trace["decodeMs"] as? NSNumber)?.doubleValue,
                seedBefore: (trace["seedBefore"] as? NSNumber)?.uint32Value,
                seedAfter: (trace["seedAfter"] as? NSNumber)?.uint32Value,
                copyDecodedAt: (trace["copyDecodedAt"] as? NSNumber)?.doubleValue,
                copyDecodeMs: (trace["copyDecodeMs"] as? NSNumber)?.doubleValue))
        }

        package func read() -> Sample {
            Sample(historyLimit: limit, receivedFrames: receivedFrames, droppedRows: receivedFrames - rows.count, rows: rows)
        }

        package func reset() {
            receivedFrames = 0
            rows.removeAll(keepingCapacity: true)
        }
    }
#endif
