import Foundation

/// A registration refresh must not restart the deadline for the same handshake.
@MainActor
final public class RelayHandshakeRecovery {
    private var task: Task<Void, Never>?
    private var operation: Task<Void, Never>?
    private var token = UUID()

    public init() { }

    public func start(interval: Duration, attempt: @escaping @MainActor @Sendable (Int) async -> Void) {
        guard task == nil else { return }
        let token = UUID()
        self.token = token
        task = Task { [weak self] in
            defer {
                if self?.token == token {
                    self?.task = nil
                    self?.operation = nil
                }
            }
            for number in 1...3 {
                do { try await Task.sleep(for: interval) } catch { return }
                guard !Task.isCancelled, let self, self.token == token else { return }
                self.operation?.cancel()
                // A stalled hello send must not hold the next timeout open.
                self.operation = Task { await attempt(number) }
            }
            await self?.operation?.value
        }
    }

    public func cancel() {
        token = UUID()
        task?.cancel()
        task = nil
        operation?.cancel()
        operation = nil
    }
}
