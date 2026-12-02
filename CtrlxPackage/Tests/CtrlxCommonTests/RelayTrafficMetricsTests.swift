import ConcurrencyExtras
import Testing
@testable import CtrlxCommon

struct RelayTrafficMetricsTests {
    @Test("Debug Mode starts fresh aggregates and selects system-log reporting only while enabled")
    func diagnosticsLifetime() {
        let reports = LockIsolated<[(RelayTrafficMetrics.Snapshot, Bool)]>([])
        let metrics = RelayTrafficMetrics(reportInterval: .zero) { snapshot, enabled in
            reports.withValue { $0.append((snapshot, enabled)) }
        }
        metrics.recordWire(.state, bytes: 100)
        #expect(reports.value.last?.1 == false)
        metrics.setDiagnosticsEnabled(true)
        #expect(metrics.snapshot().bytes.isEmpty)
        metrics.recordMessage(.terminal, jsonBytes: 50, sealedBytes: 70, rawBytes: 10)
        metrics.recordWait(.sourceQueue, since: .now)
        metrics.recordWire(.terminal, bytes: 90)
        #expect(reports.value.last?.1 == true)
        #expect(reports.value.last?.0.bytes[.state] == nil)
        #expect(reports.value.last?.0.bytes[.terminal]?.wire == 90)
        #expect(reports.value.last?.0.waits[.sourceQueue]?.reduce(0, +) == 1)
        metrics.setDiagnosticsEnabled(true)
        #expect(metrics.snapshot().bytes[.terminal]?.messages == 1)
        metrics.setDiagnosticsEnabled(false)
        metrics.recordWire(.state, bytes: 20)
        #expect(reports.value.last?.1 == false)
        #expect(reports.value.last?.0.bytes[.terminal] == nil)
        #expect(reports.value.last?.0.bytes[.state]?.wire == 20)
        #expect(reports.value.last?.0.waits.isEmpty == true)
    }

    @Test("Reports remain rate limited during bursts")
    func reportingInterval() {
        let reports = LockIsolated(0)
        let metrics = RelayTrafficMetrics(reportInterval: .seconds(60)) { _, _ in reports.withValue { $0 += 1 } }
        metrics.setDiagnosticsEnabled(true)
        for _ in 0..<100 {
            metrics.recordWire(.terminal, bytes: 100)
        }
        #expect(reports.value == 0)
        #expect(metrics.snapshot().bytes[.terminal]?.wire == 10_000)
    }
}
