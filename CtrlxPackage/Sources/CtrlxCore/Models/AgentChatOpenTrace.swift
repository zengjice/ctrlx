import CtrlxNetworking
import Foundation
import OSLog

/// Measure only the first read on activation. Clocks on paired devices need not agree.
@MainActor
final package class AgentChatOpenTrace {
    private static let logger = Logger(subsystem: "com.jicezeng.ctrlx", category: "AgentChat")
    private var start: ContinuousClock.Instant?
    private var pageReady: ContinuousClock.Instant?
    private var rendered = false
    package private(set) var needsMeasurement = false

    package init() { }

    package func begin(retained: Bool, cached: Bool) {
        start = .now
        needsMeasurement = true
        pageReady = retained || cached ? start : nil
        if retained && rendered {
            Self.logger.info("Chat open retained renderer")
            start = nil
        } else {
            rendered = false
        }
    }

    package func received(_ timing: AgentChatHostTiming?, since sent: ContinuousClock.Instant, remote: Bool, hasMessages: Bool) {
        if hasMessages, pageReady == nil {
            pageReady = .now
        }
        guard needsMeasurement else { return }
        needsMeasurement = false
        let roundTrip = AgentChatHostTiming.milliseconds(.now - sent)
        let host = timing?.totalMS ?? -1
        let transport = remote && host >= 0 ? max(0, roundTrip - host) : -1
        Self.logger.info("Chat open requestMS=\(roundTrip) hostMS=\(host) identifyMS=\(timing?.identifyMS ?? -1) historyMS=\(timing?.historyMS ?? -1) transportEstimateMS=\(transport)")
    }

    package func didRender() {
        rendered = true
        guard let start, let pageReady else { return }
        self.start = nil
        let now = ContinuousClock.now
        Self.logger.info("Chat first content totalMS=\(AgentChatHostTiming.milliseconds(now - start)) renderMS=\(AgentChatHostTiming.milliseconds(now - pageReady))")
    }
}
