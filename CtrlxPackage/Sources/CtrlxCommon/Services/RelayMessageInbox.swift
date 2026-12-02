import CtrlxNetworking
import Foundation

/// Business handlers may await sends. Keep reading forwarding ACKs while those
/// handlers run, without making business-message dispatch concurrent or unbounded.
@MainActor
final public class RelayMessageInbox {
    private var pending: [(Int, @MainActor () async -> Void)] = []
    private var bytes = 0
    private var worker: Task<Void, Never>?
    private var epoch = UUID()
    public init() { }

    public func enqueue(
        _ message: WebSocketMessage,
        bytes count: Int,
        handle: @escaping @MainActor (WebSocketMessage) async -> Void
    ) -> Bool {
        enqueue(bytes: count) { await handle(message) }
    }

    public func enqueue(bytes count: Int, handle: @escaping @MainActor () async -> Void) -> Bool {
        guard pending.count < 1_024, bytes + count <= 4 * RelayTransportFrame.maximumMessageBytes else { return false }
        bytes += count
        pending.append((count, handle))
        guard worker == nil else { return true }
        let generation = epoch
        worker = Task { [weak self] in
            guard let self else { return }
            while epoch == generation, !pending.isEmpty, !Task.isCancelled {
                let (size, handler) = pending.removeFirst()
                await handler()
                guard epoch == generation else { return }
                bytes -= size
            }
            if epoch == generation {
                worker = nil
            }
        }
        return true
    }

    public func reset() {
        epoch = UUID()
        worker?.cancel()
        worker = nil
        pending.removeAll()
        bytes = 0
    }
}
