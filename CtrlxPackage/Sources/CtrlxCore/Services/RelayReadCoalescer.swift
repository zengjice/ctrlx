import CtrlxNetworking
import Foundation

/// Shares only concurrent reads of the same resource, identity and deadline.
/// Each caller can cancel independently; the last cancellation stops the request.
@MainActor
final package class RelayReadCoalescer {
    private struct Entry {
        package let id = UUID()
        package var task: Task<Void, Never>?
        package var waiters: [UUID: CheckedContinuation<Result<CommandResponseMessage, Error>, Never>] = [:]
    }

    private var entries: [String: Entry] = [:]

    package func read(key: String, operation: @escaping @MainActor () async -> Result<CommandResponseMessage, Error>) async -> Result<CommandResponseMessage, Error> {
        let waiter = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: .failure(CancellationError()))
                    return
                }
                if entries[key] != nil {
                    entries[key]?.waiters[waiter] = continuation
                    return
                }
                var entry = Entry(waiters: [waiter: continuation])
                let id = entry.id
                entry.task = Task { [weak self] in
                    let result = await operation()
                    guard let self, self.entries[key]?.id == id, let completed = self.entries.removeValue(forKey: key) else { return }
                    for callback in completed.waiters.values {
                        callback.resume(returning: result)
                    }
                }
                entries[key] = entry
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let callback = self.entries[key]?.waiters.removeValue(forKey: waiter) else { return }
                callback.resume(returning: .failure(CancellationError()))
                if self.entries[key]?.waiters.isEmpty == true {
                    self.entries.removeValue(forKey: key)?.task?.cancel()
                }
            }
        }
    }

    package func reset() {
        let old = entries
        entries.removeAll()
        for entry in old.values {
            entry.task?.cancel()
            for callback in entry.waiters.values {
                callback.resume(returning: .failure(ViewerRelayClientError.notConnected))
            }
        }
    }
}
