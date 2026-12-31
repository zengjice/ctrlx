import Clocks
import CtrlxNetworking
import Dependencies
import Foundation

/// A route is local to this Viewer; only a snapshot's Host UUID deduplicates machines.
@MainActor
public struct DashboardEndpoint {
    public var host: DashboardHost
    public var read: @MainActor @Sendable () async throws -> DashboardSnapshot

    public init(host: DashboardHost, read: @escaping @MainActor @Sendable () async throws -> DashboardSnapshot) {
        self.host = host
        self.read = read
    }

    public static func remote(_ host: PairedHost, manager: ViewerConnectionManager?, usage: UsageOverview? = nil) -> Self {
        let connection = manager?.connection(for: host.id)
        return Self(host: DashboardHost(
            id: host.id, name: host.displayName, isConnected: connection?.isHostConnected == true,
            isSupported: connection?.relayClient.hostSupportsDashboard == true,
            legacyUsage: usage
        )) {
            guard let connection, connection.isHostConnected else { throw ViewerRelayClientError.notConnected }
            let response = try await connection.relayClient.sendCommand(ReadDashboard(), paneId: "").get()
            guard connection.isHostConnected else { throw ViewerRelayClientError.notConnected }
            guard response.success, let snapshot = response.dashboard else {
                throw ViewerRelayClientError.commandFailed(response.error ?? "Dashboard data is unavailable.")
            }
            return snapshot
        }
    }

    fileprivate func fetch(now: @MainActor @Sendable () -> Date = { Date() }) async -> DashboardHost {
        var result = host
        let started = now()
        do {
            result.snapshot = try await read()
            result.requestedAt = started
            result.receivedAt = now()
        } catch { result.error = "Could not refresh. Showing the last observation." }
        return result
    }
}

@Observable
@MainActor
final public class DashboardStore {
    public private(set) var hosts: [DashboardHost] = [] {
        didSet {
            syncLowQuotaCount()
        }
    }

    /// Scalar count of low-quota accounts, updated only when the count changes.
    public private(set) var lowQuotaCount = 0
    public private(set) var isRefreshing = false
    public private(set) var cacheError: String?
    public private(set) var notificationError: String?
    public private(set) var quotaRecoveryNotices: [DashboardQuotaRecoveryNotice] = []
    public var lowQuotaAlertsEnabled: Bool {
        didSet {
            preferences.setBool(lowQuotaAlertsEnabled, "dashboard.lowQuotaAlerts")
            quotaAlerts = DashboardQuotaAlertTracker()
        }
    }

    @ObservationIgnored @Dependency(PreferencesService.self) private var preferences
    @ObservationIgnored @Dependency(DashboardNotificationClient.self) private var notifications
    @ObservationIgnored private var quotaAlerts = DashboardQuotaAlertTracker()
    @ObservationIgnored private var refreshWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var pendingForcedRefresh: PendingForcedRefresh?
    @ObservationIgnored private var restored = false
    @ObservationIgnored private var lastSavedAt: Date?
    @ObservationIgnored package var quotaNow: @MainActor @Sendable () -> Date = { Date() }
    @ObservationIgnored package var quotaSleep: @MainActor @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    }

    @ObservationIgnored private nonisolated(unsafe) var lowQuotaExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var scheduledLowQuotaDeadline: Date?
    private static let key = "dashboard.snapshots.v1"
    private static let quotaRecoveryKey = "dashboard.quotaRecoveries.v1"

    private struct PendingForcedRefresh {
        package var prepares: [@MainActor () async -> Void]
        package var endpoints: @MainActor () -> [DashboardEndpoint]
        package var requiresFresh: Bool
        package var completions: [@MainActor () async -> Void]
        package var waiters: [CheckedContinuation<Void, Never>]
    }

    public init() {
        @Dependency(PreferencesService.self) var preferences
        self.lowQuotaAlertsEnabled = preferences.optionalBool("dashboard.lowQuotaAlerts") ?? true
        if let data = preferences.data(Self.quotaRecoveryKey) {
            self.quotaRecoveryNotices = (try? JSONDecoder().decode([DashboardQuotaRecoveryNotice].self, from: data)) ?? []
        }
    }

    deinit {
        lowQuotaExpiryTask?.cancel()
    }

    public func quotaSummaries(at date: Date? = nil) -> [DashboardQuotaSummary] {
        let effectiveDate = date ?? quotaNow()
        return DashboardOverview.accounts(in: hosts).map { DashboardQuotaSummary(group: $0, at: effectiveDate) }
    }

    /// Recomputes `lowQuotaCount` at the current clock time and schedules a single
    /// wakeup for the earliest freshness/reset transition that can change it.
    @discardableResult
    public func syncLowQuotaCount() -> [DashboardQuotaSummary] {
        let currentNow = quotaNow()
        let groups = DashboardOverview.accounts(in: hosts)
        let summaries = groups.map { DashboardQuotaSummary(group: $0, at: currentNow) }
        let next = summaries.filter(\.isLow).count
        if next != lowQuotaCount {
            lowQuotaCount = next
        }
        scheduleLowQuotaExpiry(for: groups, at: currentNow)
        return summaries
    }

    private func scheduleLowQuotaExpiry(for groups: [DashboardAccountGroup], at now: Date) {
        guard let deadline = nextLowQuotaTransitionDate(for: groups, at: now) else {
            lowQuotaExpiryTask?.cancel()
            lowQuotaExpiryTask = nil
            scheduledLowQuotaDeadline = nil
            return
        }
        if scheduledLowQuotaDeadline == deadline, lowQuotaExpiryTask != nil {
            return
        }
        lowQuotaExpiryTask?.cancel()
        scheduledLowQuotaDeadline = deadline
        let delay = min(max(0.01, deadline.timeIntervalSince(now)), 3_600)
        let sleep = quotaSleep
        lowQuotaExpiryTask = Task { @MainActor [weak self] in
            do {
                try await sleep(.milliseconds(Int64((delay * 1_000).rounded(.up))))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.lowQuotaExpiryTask = nil
            self.scheduledLowQuotaDeadline = nil
            self.syncLowQuotaCount()
        }
    }

    private func nextLowQuotaTransitionDate(
        for groups: [DashboardAccountGroup],
        at now: Date
    ) -> Date? {
        var earliest: Date?
        let margin: TimeInterval = 0.01

        func consider(_ candidate: Date) {
            guard candidate > now else { return }
            if let current = earliest {
                if candidate < current {
                    earliest = candidate
                }
            } else {
                earliest = candidate
            }
        }

        for group in groups {
            guard case .verified = group.id, let selected = group.selection, !selected.uncertain else { continue }
            let source = selected.source
            guard
                !source.isHistorical, source.host.isConnected, source.host.error == nil,
                source.account.authentication == .signedIn, source.account.availability == .available,
                let received = source.host.receivedAt,
                let interval = source.interval
            else { continue }

            let receivedExpiry = received.addingTimeInterval(120 + margin)
            let observedExpiry = interval.lowerBound.addingTimeInterval(300 + margin)
            let freshnessExpiry = min(receivedExpiry, observedExpiry)

            if now < interval.upperBound.addingTimeInterval(-5) {
                let becomesCurrentAt = interval.upperBound.addingTimeInterval(-5 + margin)
                if becomesCurrentAt < freshnessExpiry {
                    let lowAtEntry = source.account.windows.contains {
                        ($0.remainingPercent(at: becomesCurrentAt) ?? .infinity) <= 10
                    }
                    if lowAtEntry {
                        consider(becomesCurrentAt)
                    }
                }
                continue
            }

            guard
                now <= received.addingTimeInterval(120),
                interval.lowerBound >= now.addingTimeInterval(-300)
            else { continue }

            let activeLowWindows = source.account.windows.filter {
                ($0.remainingPercent(at: now) ?? .infinity) <= 10
            }
            guard !activeLowWindows.isEmpty else { continue }

            var groupExpiry = freshnessExpiry
            if
                activeLowWindows.allSatisfy({ $0.resetsAt != nil }),
                let latestLowReset = activeLowWindows.compactMap(\.resetsAt).max() {
                groupExpiry = min(groupExpiry, latestLowReset.addingTimeInterval(margin))
            }
            consider(groupExpiry)
        }
        return earliest
    }

    public func markQuotaRecoveryRead(_ id: DashboardQuotaRecoveryNotice.ID) {
        guard quotaRecoveryNotices.contains(where: { $0.id == id }) else { return }
        quotaRecoveryNotices.removeAll { $0.id == id }
        saveQuotaRecoveryNotices()
    }

    /// A lightweight account monitor; the open Dashboard still requests its faster resource refresh.
    public func monitor(endpoints: @MainActor () -> [DashboardEndpoint]) async {
        @Dependency(\.continuousClock) var continuousClock
        let clock = AnyClock(continuousClock)
        let initialDeadline = clock.now.advanced(by: .seconds(60))
        var isStarting = true
        while !Task.isCancelled {
            // A replacement monitor must wait for the cancelled read to drain,
            // then resolve the latest connections rather than keep old endpoints.
            while isRefreshing {
                await withCheckedContinuation { refreshWaiters.append($0) }
                guard !Task.isCancelled else { return }
            }
            await refresh(endpoints())
            guard !Task.isCancelled else { return }
            isStarting = isStarting && clock.now < initialDeadline && awaitingInitialQuota
            do { try await clock.sleep(for: isStarting ? .seconds(5) : .seconds(30)) }
            catch { return }
        }
    }

    private var awaitingInitialQuota: Bool {
        hosts.contains { host in
            guard host.isConnected, host.isSupported, host.error == nil else { return false }
            guard let snapshot = host.snapshot else { return true }
            if snapshot.accounts.isEmpty {
                return true
            }
            return snapshot.accounts.contains { account in
                if account.availability == .waiting {
                    return true
                }
                guard
                    account.availability == .available, account.authentication == .signedIn,
                    let observed = account.quotaObservedAt else { return false }
                return snapshot.generatedAt.timeIntervalSince(observed) >= 60
            }
        }
    }

    public func refresh(_ endpoints: [DashboardEndpoint]) async {
        guard !isRefreshing, !Task.isCancelled else { return }
        await runRefreshLoop(initialPrepare: nil, initialEndpoints: { endpoints }, initialCompletion: nil)
    }

    /// Executes a forced refresh serialized across EVERY entry point (`monitor`,
    /// `DashboardView`, and Host `refreshDashboardNow`). When another refresh is
    /// already in flight, queues a single coalesced follow-up pass that runs its
    /// `prepare` hook (e.g. cache invalidation) immediately after the active
    /// pass finishes, instead of being dropped by `guard !isRefreshing`.
    /// When multiple forced callers overlap, a non-fresh caller (`requiresFresh == false`)
    /// never downgrades a queued fresh endpoint closure (`R17`).
    public func refreshForced(
        requiresFresh: Bool = true,
        prepare: (@MainActor () async -> Void)? = nil,
        endpoints: @escaping @MainActor () -> [DashboardEndpoint],
        completion: (@MainActor () async -> Void)? = nil
    ) async {
        guard !Task.isCancelled else { return }
        if isRefreshing {
            await withCheckedContinuation { continuation in
                if var existing = pendingForcedRefresh {
                    if let prepare { existing.prepares.append(prepare) }
                    if requiresFresh || !existing.requiresFresh {
                        existing.endpoints = endpoints
                        existing.requiresFresh = existing.requiresFresh || requiresFresh
                    }
                    if let completion { existing.completions.append(completion) }
                    existing.waiters.append(continuation)
                    pendingForcedRefresh = existing
                } else {
                    pendingForcedRefresh = PendingForcedRefresh(
                        prepares: prepare.map { [$0] } ?? [],
                        endpoints: endpoints,
                        requiresFresh: requiresFresh,
                        completions: completion.map { [$0] } ?? [],
                        waiters: [continuation]
                    )
                }
            }
            return
        }
        await runRefreshLoop(initialPrepare: prepare, initialEndpoints: endpoints, initialCompletion: completion)
    }

    private func runRefreshLoop(
        initialPrepare: (@MainActor () async -> Void)?,
        initialEndpoints: @MainActor () -> [DashboardEndpoint],
        initialCompletion: (@MainActor () async -> Void)?
    ) async {
        isRefreshing = true
        defer {
            isRefreshing = false
            if let leftover = pendingForcedRefresh {
                pendingForcedRefresh = nil
                for waiter in leftover.waiters {
                    waiter.resume()
                }
            }
            let waiters = refreshWaiters
            refreshWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }

        if let initialPrepare {
            await initialPrepare()
        }
        await performRefresh(initialEndpoints())
        if let initialCompletion {
            await initialCompletion()
        }

        while let pending = pendingForcedRefresh {
            pendingForcedRefresh = nil
            // Run queued forced refreshes in an unstructured MainActor task so
            // cancellation of the previous monitor tick cannot drop a separate
            // caller's forced refresh.
            await Task { @MainActor in
                for prepare in pending.prepares {
                    await prepare()
                }
                await performRefresh(pending.endpoints())
                for completion in pending.completions {
                    await completion()
                }
            }.value
            for waiter in pending.waiters {
                waiter.resume()
            }
        }
    }

    private func performRefresh(_ endpoints: [DashboardEndpoint]) async {
        guard !Task.isCancelled else { return }
        if !restored {
            restored = true
            if let data = preferences.data(Self.key) {
                do { hosts = try JSONDecoder().decode([DashboardHost].self, from: data) }
                catch { cacheError = "Saved Dashboard data could not be read." }
            }
        }
        let previous = Dictionary(hosts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        hosts = endpoints.map { endpoint in
            var host = endpoint.host
            if let cached = previous[host.id] {
                host.snapshot = cached.snapshot
                host.requestedAt = cached.requestedAt
                host.receivedAt = cached.receivedAt
                host.quotaObservations = rememberingQuotas(from: cached)
                if host.legacyUsage == nil {
                    host.legacyUsage = cached.legacyUsage
                }
            }
            return host
        }
        let now = quotaNow
        await withTaskGroup(of: DashboardHost.self) { group in
            for endpoint in endpoints where endpoint.host.isConnected && endpoint.host.isSupported {
                group.addTask { await endpoint.fetch(now: now) }
            }
            for await host in group {
                guard !Task.isCancelled, let index = hosts.firstIndex(where: { $0.id == host.id }) else { continue }
                if host.snapshot != nil {
                    var updated = host
                    updated.quotaObservations = hosts[index].quotaObservations
                    hosts[index] = updated
                } else {
                    hosts[index].error = host.error
                }
            }
        }
        guard !Task.isCancelled else { return }
        pruneQuotaObservations()
        let currentNow = quotaNow()
        if lowQuotaAlertsEnabled {
            let tracking = quotaAlerts.updateDetailed(hosts: hosts, at: currentNow)
            for alert in tracking.alerts {
                do {
                    try await notifications.notify(alert)
                    notificationError = nil
                } catch { notificationError = "Could not deliver a low-quota notification." }
            }
            recordQuotaRecoveries(tracking.recoveries)
        }
        reconcileQuotaRecoveries()
        let accountBindingsChanged = hosts.contains { host in
            let old = previous[host.id]?.snapshot?.accounts ?? []
            let current = host.snapshot?.accounts ?? []
            return old.map(\.id) != current.map(\.id) || old.map(\.identity) != current.map(\.identity)
        }
        if accountBindingsChanged || (lastSavedAt.map { currentNow.timeIntervalSince($0) >= 60 } ?? true) {
            do {
                try preferences.setData(JSONEncoder().encode(hosts), Self.key)
                lastSavedAt = currentNow
                cacheError = nil
            } catch { cacheError = "Dashboard data could not be saved for offline viewing." }
        }
    }

    private func rememberingQuotas(from host: DashboardHost) -> [DashboardQuotaObservation]? {
        var observations = host.quotaObservations ?? []
        for account in host.snapshot?.accounts ?? [] {
            let source = DashboardAccountGroup.Source(host: host, account: account)
            guard account.hasQuotaData, let identity = account.verifiedQuotaIdentity, let interval = source.interval else { continue }
            guard
                !observations.contains(where: {
                    $0.account.verifiedQuotaIdentity == identity && ($0.account == account || $0.interval.lowerBound > interval.upperBound)
                }) else { continue }
            // Keep overlapping readings for the existing uncertainty rules;
            // only a provably newer observation may discard an older one.
            observations.removeAll { $0.account.verifiedQuotaIdentity == identity && interval.lowerBound > $0.interval.upperBound }
            observations.append(.init(account: account, interval: interval))
        }
        return observations.isEmpty ? nil : observations
    }

    private func pruneQuotaObservations() {
        guard !hasUnresolvedQuotaAccounts else { return }
        let identities = Set(DashboardOverview.uniqueHosts(hosts).flatMap { $0.snapshot?.accounts ?? [] }.compactMap(\.verifiedQuotaIdentity))
        for index in hosts.indices {
            let retained = hosts[index].quotaObservations?.filter { $0.account.verifiedQuotaIdentity.map { identities.contains($0) } == true } ?? []
            hosts[index].quotaObservations = retained.isEmpty ? nil : retained
        }
    }

    private func recordQuotaRecoveries(_ recoveries: [DashboardQuotaRecoveryNotice]) {
        guard !recoveries.isEmpty else { return }
        var byID = Dictionary(uniqueKeysWithValues: quotaRecoveryNotices.map { ($0.id, $0) })
        for recovery in recoveries {
            byID[recovery.id] = recovery
        }
        quotaRecoveryNotices = byID.values.sorted { $0.recoveredAt < $1.recoveredAt }
        saveQuotaRecoveryNotices()
    }

    private func reconcileQuotaRecoveries() {
        // A waiting or failed account snapshot has no stable identity yet, so it
        // cannot prove that a previously known account was removed.
        guard !hasUnresolvedQuotaAccounts else { return }
        let accounts = Set(DashboardOverview.accounts(in: hosts).map { $0.id.quotaRecoveryID })
        let retained = quotaRecoveryNotices.filter { accounts.contains($0.accountID) }
        guard retained.count != quotaRecoveryNotices.count else { return }
        quotaRecoveryNotices = retained
        saveQuotaRecoveryNotices()
    }

    private var hasUnresolvedQuotaAccounts: Bool {
        hosts.contains { host in
            guard let snapshot = host.snapshot else {
                // Disconnect clears the advertised capability before account
                // identity is known. Only a connected Host may definitively
                // report that it does not support the Dashboard.
                return host.isSupported || !host.isConnected
            }
            return snapshot.accounts.contains {
                $0.availability == .waiting || $0.availability == .failed
            }
        }
    }

    private func saveQuotaRecoveryNotices() {
        do {
            let data = try JSONEncoder().encode(quotaRecoveryNotices)
            preferences.setData(data, Self.quotaRecoveryKey)
        } catch {
            cacheError = "Quota recovery notices could not be saved."
        }
    }
}
