import CtrlxNetworking
import Foundation
import os.lock
import OSLog

/// Debug-only stage timing. IDs are local correlation fields, never metric labels.
package enum HostTerminalRequestMetrics {
    private static let enabled = OSAllocatedUnfairLock(initialState: false)
    private static let logger = Logger(subsystem: "com.jicezeng.ctrlx", category: "terminal-request")
    package static func setEnabled(_ value: Bool) {
        enabled.withLock { $0 = value }
    }

    package static func record(_ command: CommandMessage, stage: String, since start: ContinuousClock.Instant) {
        guard enabled.withLock({ $0 }) else { return }
        let duration = start.duration(to: .now).components
        let milliseconds = duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000
        let kind = if case .setSharedTerminalLayout = command.command {
            "sharedLayout"
        } else {
            "terminal"
        }
        logger.notice("Terminal request id=\(command.id.uuidString, privacy: .public) kind=\(kind, privacy: .public) stage=\(stage, privacy: .public) durationMs=\(milliseconds)")
    }
}
