import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

@Suite("Dashboard today usage availability")
struct DashboardTodayUsageSummaryTests {
    private func utcDate(_ iso: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: iso))
    }

    private func host(
        id: String,
        hostUUID: UUID = UUID(),
        connected: Bool = true,
        generatedDay: String? = "2026-12-27",
        todayTokens: Int = 0,
        todaySessions: Int = 0,
        generatedAt: Date,
        receivedAt: Date?
    ) -> DashboardHost {
        let usage = generatedDay.map {
            UsageOverview(
                generatedDay: $0,
                todayTokens: todayTokens,
                todaySessionCount: todaySessions
            )
        }
        let snapshot = generatedDay == nil ? nil : DashboardSnapshot(
            hostID: hostUUID,
            generatedAt: generatedAt,
            timeZoneIdentifier: "UTC",
            accounts: [],
            usage: usage
        )
        return DashboardHost(
            id: id,
            name: id,
            isConnected: connected,
            isSupported: true,
            snapshot: snapshot,
            requestedAt: generatedAt,
            receivedAt: receivedAt
        )
    }

    @Test("No snapshots or stale cross-day offline caches report hasAnyData == false instead of zero usage")
    func missingOrStaleUsageIsUnknown() throws {
        let now = try utcDate("2026-12-27T12:00:00Z")
        let noSnapshot = [host(id: "a", generatedDay: nil, generatedAt: now, receivedAt: nil)]
        let emptySummary = DashboardOverview.todayUsageSummary(in: noSnapshot, at: now)
        #expect(!emptySummary.hasAnyData)
        #expect(emptySummary.validHosts == 0)
        #expect(emptySummary.totalHosts == 1)

        // Cached snapshot from yesterday must not be presented as today's zero usage.
        let staleOffline = [
            host(
                id: "b",
                connected: false,
                generatedDay: "2026-12-26",
                todayTokens: 5_000,
                todaySessions: 4,
                generatedAt: now,
                receivedAt: now
            ),
        ]
        let staleSummary = DashboardOverview.todayUsageSummary(in: staleOffline, at: now)
        #expect(!staleSummary.hasAnyData)
        #expect(staleSummary.validHosts == 0)
    }

    @Test("Real zero usage is distinguished from missing data and partial coverage is tracked")
    func realZeroAndPartialCoverage() throws {
        let now = try utcDate("2026-12-27T12:00:00Z")
        let realZeroHost = host(
            id: "zero",
            connected: true,
            generatedDay: "2026-12-27",
            todayTokens: 0,
            todaySessions: 0,
            generatedAt: now,
            receivedAt: now
        )
        let zeroSummary = DashboardOverview.todayUsageSummary(in: [realZeroHost], at: now)
        #expect(zeroSummary.hasAnyData)
        #expect(!zeroSummary.isPartialCoverage)
        #expect(zeroSummary.tokens == 0)
        #expect(zeroSummary.observedSessions == 0)
        #expect(zeroSummary.validHosts == 1)

        let offlineMissingHost = host(id: "offline", connected: false, generatedDay: nil, generatedAt: now, receivedAt: nil)
        let partialSummary = DashboardOverview.todayUsageSummary(in: [realZeroHost, offlineMissingHost], at: now)
        #expect(partialSummary.hasAnyData)
        #expect(partialSummary.isPartialCoverage)
        #expect(partialSummary.validHosts == 1)
        #expect(partialSummary.totalHosts == 2)
    }
}
