import CtrlxNetworking
import Foundation
import Logging
import os

/// Bounded, content-free aggregates. No account, pane, URL or command labels.
final public class RelayTrafficMetrics: Sendable {
    public enum Wait: String, CaseIterable, Sendable { case sourceQueue, encoding, encryption, decryption, decoding, forwarding, commandRoundTrip }
    public struct Bytes: Sendable, Equatable {
        public var rawSamples = 0
        public var raw = 0
        public var messages = 0
        public var json = 0
        public var sealed = 0
        public var wire = 0
    }

    public struct Snapshot: Sendable {
        public var bytes: [RelayTrafficClass: Bytes] = [:]
        public var waits: [Wait: [Int]] = [:]
    }

    private struct State {
        package var snapshot = Snapshot()
        package var nextEmission = ContinuousClock.now
        package var diagnosticsEnabled = false
    }

    public static let shared = RelayTrafficMetrics()
    public static let bucketsMilliseconds = [1, 5, 10, 25, 50, 100, 250, 500, 1_000, 2_500, 5_000, 10_000, 30_000, Int.max]
    private let state = OSAllocatedUnfairLock(initialState: State())
    private static let logger = Logging.Logger(label: "com.jicezeng.ctrlx.relaytraffic")
    private static let systemLogger = os.Logger(subsystem: "com.jicezeng.ctrlx", category: "relay-traffic")
    private let reportInterval: Duration
    private let emit: @Sendable (Snapshot, Bool) -> Void

    public convenience init() {
        self.init(reportInterval: .seconds(10), emit: Self.log)
    }

    package init(reportInterval: Duration, emit: @escaping @Sendable (Snapshot, Bool) -> Void) {
        self.reportInterval = reportInterval
        self.emit = emit
    }

    /// Enable system-log reports without restarting the App with LOG_LEVEL=debug.
    public func setDiagnosticsEnabled(_ enabled: Bool) {
        state.withLock {
            guard $0.diagnosticsEnabled != enabled else { return }
            $0.diagnosticsEnabled = enabled
            $0.snapshot = Snapshot()
            $0.nextEmission = .now + reportInterval
        }
    }

    public func snapshot() -> Snapshot {
        state.withLock { $0.snapshot }
    }

    public func recordMessage(_ kind: RelayTrafficClass, jsonBytes: Int, sealedBytes: Int, rawBytes: Int? = nil) {
        state.withLock {
            if let rawBytes {
                $0.snapshot.bytes[kind, default: Bytes()].rawSamples += 1
                $0.snapshot.bytes[kind, default: Bytes()].raw += rawBytes
            }
            $0.snapshot.bytes[kind, default: Bytes()].messages += 1
            $0.snapshot.bytes[kind, default: Bytes()].json += jsonBytes
            $0.snapshot.bytes[kind, default: Bytes()].sealed += sealedBytes
        }
    }

    public func recordWire(_ kind: RelayTrafficClass, bytes: Int) {
        state.withLock { $0.snapshot.bytes[kind, default: Bytes()].wire += bytes }
        emitIfNeeded()
    }

    public func recordWait(_ kind: Wait, since start: ContinuousClock.Instant) {
        let duration = start.duration(to: .now).components
        let milliseconds = Int(duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000)
        let index = Self.bucketsMilliseconds.firstIndex { milliseconds <= $0 } ?? Self.bucketsMilliseconds.count - 1
        state.withLock {
            $0.snapshot.waits[kind, default: Array(repeating: 0, count: Self.bucketsMilliseconds.count)][index] += 1
        }
    }

    private func emitIfNeeded() {
        let report: (Snapshot, Bool)? = state.withLock {
            guard ContinuousClock.now >= $0.nextEmission else { return nil }
            $0.nextEmission = .now + reportInterval
            return ($0.snapshot, $0.diagnosticsEnabled)
        }
        guard let report else { return }
        emit(report.0, report.1)
    }

    private static func log(_ snapshot: Snapshot, diagnosticsEnabled: Bool) {
        let bytes = RelayTrafficClass.allCases.compactMap { kind -> String? in
            guard let value = snapshot.bytes[kind] else { return nil }
            return "\(kind.rawValue)=\(value.messages)/\(value.rawSamples):\(value.raw)/\(value.json)/\(value.sealed)/\(value.wire)"
        }.joined(separator: " ")
        let waits = Wait.allCases.compactMap { kind in snapshot.waits[kind].map { "\(kind.rawValue)=\($0)" } }.joined(separator: " ")
        if diagnosticsEnabled {
            let queue = TerminalTransportMetrics.shared.snapshot().queues[.webSocketSend]
            systemLogger.notice("Relay traffic messages/rawSamples:raw/json/sealed/wire: \(bytes, privacy: .public); wait buckets ms: \(waits, privacy: .public); pending sends: \(queue?.currentDepth ?? 0)")
        } else {
            logger.debug("Relay traffic messages/rawSamples:raw/json/sealed/wire: \(bytes); wait buckets ms: \(waits)")
        }
    }
}
