import CtrlxNetworking
import Foundation
import NIOCore
import Synchronization

struct RelayInboundFrame: Sendable {
    let data: Data
    let kind: RelayFrameKind
    var receivedAt = ContinuousClock.now
}

/// One connection's FIFO, including its validation barrier. Enqueue MUST run
/// synchronously on the WebSocket event loop, before creating any async work.
/// A single consumer awaits each complete decode/forward before taking the next
/// event. Actor isolation alone cannot provide that guarantee across awaits.
final class RelayInboundQueue: Sendable {
    enum Event: Sendable {
        case frame(RelayInboundFrame)
        case connected
    }

    enum Admission: Equatable {
        case accepted
        case overflow
        case closed
    }

    private struct State {
        var pending = CircularBuffer<Event>()
        var pendingBytes = 0
        var validated = false
        var finished = false
        var accountBudget: (RelayAccountIngressBudget, String)?

        mutating func finish() {
            if let (budget, account) = accountBudget {
                let count = pending.reduce(0) {
                    count, event in if case .frame = event {
                        count + 1
                    } else {
                        count
                    }
                }
                budget.release(account: account, bytes: pendingBytes, frames: count)
            }
            finished = true
            pending.removeAll(keepingCapacity: false)
            pendingBytes = 0
        }
    }

    private let state = Mutex(State())
    private let maximumPendingFrames: Int
    private let maximumPendingBytes: Int
    private let maximumUnvalidatedBytes: Int
    // Only wakeups are coalesced; terminal frames are NEVER dropped/coalesced.
    private let wakeups: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init(
        maximumPendingFrames: Int = 1_024,
        maximumPendingBytes: Int = 8 * RelayPayloadLimits.maxWebSocketFrameBytes,
        maximumUnvalidatedBytes: Int = RelayPayloadLimits.maxWebSocketFrameBytes
    ) {
        self.maximumPendingFrames = maximumPendingFrames
        self.maximumPendingBytes = maximumPendingBytes
        self.maximumUnvalidatedBytes = maximumUnvalidatedBytes
        (self.wakeups, self.continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func enqueue(_ frame: RelayInboundFrame) -> Admission {
        state.withLock { state in
            guard !state.finished else { return .closed }
            let limit = state.validated ? maximumPendingBytes : maximumUnvalidatedBytes
            guard
                state.pending.count < maximumPendingFrames,
                frame.data.count <= limit - state.pendingBytes
            else {
                state.finish()
                continuation.finish()
                return .overflow
            }
            if let (budget, account) = state.accountBudget, !budget.reserve(account: account, bytes: frame.data.count) {
                state.finish()
                continuation.finish()
                return .overflow
            }
            state.pending.append(.frame(frame))
            state.pendingBytes += frame.data.count
            continuation.yield()
            return .accepted
        }
    }

    func configureAccountBudget(_ budget: RelayAccountIngressBudget, account: String) -> Bool {
        state.withLock { state in
            guard !state.validated, !state.finished, state.accountBudget == nil else { return false }
            let count = state.pending.reduce(0) {
                count, event in if case .frame = event {
                    count + 1
                } else {
                    count
                }
            }
            guard budget.reserve(account: account, bytes: state.pendingBytes, frames: count) else { return false }
            state.accountBudget = (budget, account)
            return true
        }
    }

    /// Preserves the old ordering: early registration frames are processed before
    /// the connected notification, and subsequent frames follow the same FIFO.
    func activate() {
        state.withLock { state in
            guard !state.finished, !state.validated else { return }
            state.validated = true
            state.pending.append(.connected)
            continuation.yield()
        }
    }

    /// Exactly one caller per connection. The bound covers queued data; at most
    /// one additional WebSocket frame is being processed at any time.
    func consume(_ handle: @Sendable (Event) async -> Void) async {
        defer { finish() }
        for await _ in wakeups {
            while !Task.isCancelled, let event = takeNext() {
                await handle(event)
                if case let .frame(frame) = event {
                    state.withLock { state in
                        if let (budget, account) = state.accountBudget {
                            budget.release(account: account, bytes: frame.data.count)
                        }
                    }
                }
            }
            if isFinished || Task.isCancelled {
                return
            }
        }
    }

    private func takeNext() -> Event? {
        state.withLock { state in
            guard state.validated, !state.finished, !state.pending.isEmpty else { return nil }
            let event = state.pending.removeFirst()
            if case let .frame(frame) = event {
                state.pendingBytes -= frame.data.count
            }
            return event
        }
    }

    var isFinished: Bool {
        state.withLock { $0.finished }
    }

    func finish() {
        state.withLock { state in
            state.finish()
            continuation.finish()
        }
    }
}
