import CtrlxNetworking
import Logging
import NIOCore

/// APNs latency must never hold up a Host's ordered WebSocket receiver.
actor APNsSendQueue {
    private struct Pending {
        let payload: EncryptedPushPayload
        let pairId: String
        let byteCount: Int
    }

    private let send: @Sendable (EncryptedPushPayload, String, String) async -> Void
    private let maximumPendingCount: Int
    private let maximumPendingBytes: Int
    private let logger = Logger(label: "apns-send-queue")
    private var pending: [String: CircularBuffer<Pending>] = [:]
    // Include active sends so adding destinations cannot evade the global bounds.
    private var outstandingCount = 0
    private var pendingBytes = 0
    private var workers: [String: Task<Void, Never>] = [:]
    private var stopped = false

    init(
        maximumPendingCount: Int = 256,
        maximumPendingBytes: Int = 1_048_576,
        send: @escaping @Sendable (EncryptedPushPayload, String, String) async -> Void
    ) {
        self.maximumPendingCount = maximumPendingCount
        self.maximumPendingBytes = maximumPendingBytes
        self.send = send
    }

    @discardableResult
    func enqueue(payload: EncryptedPushPayload, pairId: String, destination: String = "") -> Bool {
        guard !stopped else { return false }
        let byteCount = payload.encryptedContent.ciphertext.count
            + payload.encryptedContent.senderKeyId.utf8.count
            + payload.pairId.utf8.count + pairId.utf8.count
        guard
            outstandingCount < maximumPendingCount,
            byteCount <= maximumPendingBytes - pendingBytes
        else {
            logger.error("APNs queue full; rejecting push", metadata: ["pairId": "\(pairId)"])
            return false
        }
        pending[destination, default: CircularBuffer()].append(.init(payload: payload, pairId: pairId, byteCount: byteCount))
        outstandingCount += 1
        pendingBytes += byteCount
        if workers[destination] == nil {
            workers[destination] = Task { await drain(destination: destination) }
        }
        return true
    }

    private func drain(destination: String) async {
        defer { workers[destination] = nil }
        while !Task.isCancelled, var queue = pending[destination], !queue.isEmpty {
            let next = queue.removeFirst()
            pending[destination] = queue.isEmpty ? nil : queue
            // Rate admission may wait; only this destination's order is held.
            // APNsService applies its timeout to the HTTP send after admission.
            await send(next.payload, next.pairId, destination)
            outstandingCount -= 1
            pendingBytes -= next.byteCount
        }
    }

    func shutdown() async {
        stopped = true
        pending.removeAll()
        let active = Array(workers.values)
        for worker in active {
            worker.cancel()
        }
        for worker in active {
            await worker.value
        }
        outstandingCount = 0
        pendingBytes = 0
    }
}
