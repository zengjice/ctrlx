import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

struct DashboardToolbarAccountTests {
    private let now = Date(timeIntervalSince1970: 1_792_232_400)

    private func host(name: String = "office", used: Double = 50, user: String = "user") -> DashboardHost {
        .init(
            id: name, name: name, isConnected: true, isSupported: true,
            snapshot: .init(hostID: UUID(), generatedAt: now, timeZoneIdentifier: "UTC", accounts: [
                .init(
                    id: "default", pluginID: "codex", providerName: "Codex", label: user, configurationLabel: "Default",
                    identity: .init(providerID: "codex", accountID: user, workspaceID: "personal", poolID: "codex"),
                    authentication: .signedIn, availability: .available, quotaObservedAt: now,
                    windows: [.init(id: "weekly", title: "7 days", usedPercent: used, resetsAt: now.addingTimeInterval(3_600))]
                ),
            ]),
            requestedAt: now, receivedAt: now
        )
    }

    @Test(arguments: [(0.0, DashboardToolbarAccount.Level.normal), (79.0, .normal), (80.0, .warning), (89.0, .warning), (90.0, .low), (100.0, .low)])
    func thresholds(used: Double, level: DashboardToolbarAccount.Level) {
        let item = DashboardToolbarAccount.accounts(in: [host(used: used)], at: now)[0]
        #expect(item.remaining == 100 - used)
        #expect(item.level == level)
    }

    @Test
    func allConstraintsAndExplicitExhaustionAreVisible() {
        var sample = host()
        sample.snapshot?.accounts[0].windows.append(.init(id: "short", title: "5 hours", usedPercent: 95))
        #expect(DashboardToolbarAccount.accounts(in: [sample], at: now)[0].remaining == 5)
        sample.snapshot?.accounts[0].limitReached = true
        let exhausted = DashboardToolbarAccount.accounts(in: [sample], at: now)[0]
        #expect(exhausted.remaining == 0)
        #expect(exhausted.status == "Limit reached")
    }

    @Test(arguments: ["offline", "failed", "error", "stale", "transportStale", "expired", "invalid", "signedOut", "unverified", "empty"])
    func unavailableIsGrayAndRetainsObservation(reason: String) {
        var sample = host()
        switch reason {
        case "offline": sample.isConnected = false
        case "failed": sample.snapshot?.accounts[0].availability = .failed
        case "error": sample.error = "Could not refresh"
        case "stale": sample.snapshot?.accounts[0].quotaObservedAt = now.addingTimeInterval(-301)
        case "transportStale": sample.receivedAt = now.addingTimeInterval(-121)
            sample.requestedAt = sample.receivedAt
        case "expired": sample.snapshot?.accounts[0].windows.append(.init(id: "short", title: "5 hours", usedPercent: 99, resetsAt: now))
        case "invalid": sample.snapshot?.accounts[0].windows[0].usedPercent = .nan
        case "signedOut": sample.snapshot?.accounts[0].authentication = .signedOut
        case "unverified": sample.snapshot?.accounts[0].identity = nil
        default: sample.snapshot?.accounts[0].windows = []
        }
        let item = DashboardToolbarAccount.accounts(in: [sample], at: now)[0]
        #expect(item.remaining == nil)
        #expect(item.level == .unknown)
        #expect(item.status != nil)
        #expect(item.account == sample.snapshot?.accounts[0] || reason == "invalid")
    }

    @Test
    func groupingAndOrderingAreIndependentOfQuotaAndHostSelection() {
        let a = host(user: "A")
        var b = host(name: "home", used: 95, user: "B")
        let sameA = host(name: "laptop", user: "A")
        let first = DashboardToolbarAccount.accounts(in: [b, a, sameA], at: now)
        #expect(first.count == 2)
        #expect(first[0].group.sources.count == 2)
        b.snapshot?.accounts[0].windows[0].usedPercent = 10
        b.snapshot?.accounts[0].label = "Renamed"
        let second = DashboardToolbarAccount.accounts(in: [sameA, a, b], at: now)
        #expect(first.map(\.id) == second.map(\.id))
    }

    @Test(arguments: ["codex", "claude-code"])
    func unsupportedAccountsRemainInDashboardOnly(pluginID: String) {
        var api = host(name: "api", user: "API account")
        api.snapshot?.accounts[0].pluginID = pluginID
        api.snapshot?.accounts[0].identity = nil
        api.snapshot?.accounts[0].availability = .unsupported
        api.snapshot?.accounts[0].windows = []
        api.snapshot?.accounts[0].quotaObservedAt = nil
        let subscription = host(name: "subscription", user: "Subscription")

        let dashboard = DashboardOverview.accounts(in: [api, subscription])
        #expect(dashboard.count == 2)
        #expect(dashboard.contains { $0.selection?.source.account == api.snapshot?.accounts[0] })
        let toolbar = DashboardToolbarAccount.accounts(in: [api, subscription], at: now)
        #expect(toolbar.count == 1)
        #expect(toolbar.first?.account.label == "Subscription")
        #expect(DashboardToolbarAccount.accounts(in: [api], at: now).isEmpty)
    }

    @Test
    func ambiguousObservationsStayGray() {
        let item = DashboardToolbarAccount.accounts(in: [host(), host(name: "home", used: 90)], at: now)[0]
        #expect(item.remaining == nil)
        #expect(item.status?.contains("Sources disagree") == true)
    }

    @Test
    func resetCannotRefillWithoutANewReading() {
        let sample = host(used: 100)
        let expired = DashboardToolbarAccount.accounts(in: [sample], at: now.addingTimeInterval(3_601))[0]
        #expect(expired.remaining == nil)
        #expect(expired.account.windows[0].usedPercent == 100)
    }

    private func unverifiedHost(name: String, pluginID: String = "antigravity", configuration: String = "Default", used: Double = 50) -> DashboardHost {
        var sample = host(name: name, used: used)
        sample.snapshot?.accounts[0].id = configuration
        sample.snapshot?.accounts[0].pluginID = pluginID
        sample.snapshot?.accounts[0].providerName = pluginID
        sample.snapshot?.accounts[0].label = configuration
        sample.snapshot?.accounts[0].identity = nil
        return sample
    }

    @Test
    func unverifiedHostsShareOneEntryWithoutMergingTheirAccounts() {
        let hosts = [unverifiedHost(name: "office", used: 10), unverifiedHost(name: "home", used: 90), unverifiedHost(name: "laptop", used: 40)]
        let items = DashboardToolbarItem.items(in: hosts, at: now)
        #expect(items.count == 1)
        #expect(items.first?.id == .unverifiedProvider("antigravity"))
        #expect(items.first?.title.contains("Account identity unverified") == true)
        #expect(items.first?.accounts.count == 3)
        #expect(items.first?.accounts.map { $0.group.sources.count } == [1, 1, 1])
        #expect(Set(items.first?.accounts.compactMap { $0.account.windows.first?.usedPercent } ?? []) == [10, 90, 40])
        #expect(items.first?.accounts.allSatisfy { $0.remaining == nil && $0.level == .unknown } == true)
        #expect(DashboardOverview.accounts(in: hosts).count == 3)
    }

    @Test
    func toolbarKeepsVerifiedAccountsAndUnverifiedProvidersSeparate() {
        let hosts = [
            unverifiedHost(name: "office"), unverifiedHost(name: "home"), unverifiedHost(name: "laptop"),
            unverifiedHost(name: "claude", pluginID: "claude-code"),
            host(name: "codex-A", user: "A"), host(name: "codex-A-copy", user: "A"), host(name: "codex-B", user: "B"),
        ]
        let items = DashboardToolbarItem.items(in: hosts, at: now)
        #expect(items.count == 4)
        #expect(items.filter(\.isProviderGroup).count == 2)
        #expect(items.filter { !$0.isProviderGroup }.count == 2)
        #expect(items.first { $0.representative.account.label == "A" }?.accounts.first?.group.sources.count == 2)
        #expect(items.filter { !$0.isProviderGroup }.allSatisfy { $0.representative.remaining == 50 })
    }

    @Test
    func unverifiedEntryIdentityAndOrderSurviveHostAndQuotaChanges() throws {
        var a = unverifiedHost(name: "a", used: 90)
        let b = unverifiedHost(name: "b", used: 10)
        let other = host()
        let initial = DashboardToolbarItem.items(in: [b, other, a], at: now)
        a.snapshot?.accounts[0].windows[0].usedPercent = 40
        let reordered = DashboardToolbarItem.items(in: [a, other, b], at: now)
        #expect(initial.map(\.id) == reordered.map(\.id))
        #expect(initial.first?.accounts.map(\.id) == reordered.first?.accounts.map(\.id))
        let removed = DashboardToolbarItem.items(in: [other, b], at: now)
        #expect(initial.map(\.id) == removed.map(\.id))
        let group = try #require(removed.first { $0.isProviderGroup })
        #expect(group.accounts.count == 1)
    }

    @Test
    func unsupportedConfigurationsDoNotCreateToolbarEntries() {
        var unsupported = unverifiedHost(name: "unsupported")
        unsupported.snapshot?.accounts[0].availability = .unsupported
        var failed = unverifiedHost(name: "failed")
        failed.snapshot?.accounts[0].availability = .failed
        failed.snapshot?.accounts[0].windows = []
        #expect(DashboardToolbarItem.items(in: [], at: now).isEmpty)
        #expect(DashboardToolbarItem.items(in: [unsupported], at: now).isEmpty)
        #expect(DashboardToolbarItem.items(in: [unsupported, failed], at: now).first?.accounts.count == 1)
    }
}
