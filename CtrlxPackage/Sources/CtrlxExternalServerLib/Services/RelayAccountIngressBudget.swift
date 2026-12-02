import Foundation
import Synchronization

/// Shared across all sockets of an authenticated account, including messages
/// being paced. This bounds server memory even if a client ignores send credit.
final class RelayAccountIngressBudget: Sendable {
    struct Usage: Sendable, Equatable { var bytes = 0
        var frames = 0
    }

    private let maximumBytes: Int
    private let maximumFrames: Int
    private let accounts = Mutex<[String: Usage]>([:])
    init(maximumBytes: Int = 8 * 1_024 * 1_024, maximumFrames: Int = 4_096) {
        self.maximumBytes = maximumBytes
        self.maximumFrames = maximumFrames
    }

    func reserve(account: String, bytes: Int, frames: Int = 1) -> Bool {
        accounts.withLock { state in
            var usage = state[account] ?? Usage()
            guard bytes >= 0, frames >= 0, bytes <= maximumBytes - usage.bytes, frames <= maximumFrames - usage.frames else { return false }
            usage.bytes += bytes
            usage.frames += frames
            if usage.frames > 0 {
                state[account] = usage
            }
            return true
        }
    }

    func release(account: String, bytes: Int, frames: Int = 1) {
        accounts.withLock { state in
            guard var usage = state[account] else { return }
            usage.bytes -= bytes
            usage.frames -= frames
            if usage.frames == 0 {
                state.removeValue(forKey: account)
            } else {
                state[account] = usage
            }
        }
    }

    func usage(account: String) -> Usage {
        accounts.withLock { $0[account] ?? Usage() }
    }
}
