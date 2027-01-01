import Crypto
import CtrlxNetworking
import Foundation
import NIOPosix
import Synchronization

struct RelayPrincipal: Sendable {
    let credentialHash: String
    let accountID: String
    let pairID: String?
    let role: String
    let deviceID: String?
}

public struct RelayAccountKey: Codable, Sendable {
    public let accountID: String
    public let key: String
}

public struct RelayAccountConfiguration: Codable, Sendable {
    public let accountID: String
    public let name: String
    public let enabled: Bool
    public let monthlyBytes: Int64
    public let rateLimitBitsPerSecond: Int64
    public var rateLimitMbps: Double {
        Double(rateLimitBitsPerSecond) / 1_000_000
    }
}

/// All database work runs on one dedicated pool thread, never the network loop
/// or Swift's cooperative executor. Transactions also coordinate admin processes.
final public class RelayAccessService: Sendable {
    public static let defaultRateLimitBitsPerSecond: Int64 = 2_500_000
    static let cacheTTL: Duration = .seconds(1)
    static let flushByteThreshold: Int64 = 1_048_576
    static let flushTimeThreshold: Duration = .milliseconds(500)

    let authenticationHelpMessage: String?
    private let pool: NIOThreadPool
    private let database: RelaySQLite
    private let rateLimiter = RelayAccountRateLimiter()
    private let ledger: UsageLedger
    private let rateChangeHandler = Mutex<(@Sendable (String, Int64) async -> Void)?>(nil)

    private init(pool: NIOThreadPool, database: RelaySQLite, authenticationHelpMessage: String?) {
        self.pool = pool
        self.database = database
        let help = authenticationHelpMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.authenticationHelpMessage = help.isEmpty ? nil : help
        self.ledger = UsageLedger(pool: pool, database: database)
    }

    func setOnAccountRateChanged(_ handler: (@Sendable (String, Int64) async -> Void)?) {
        rateChangeHandler.withLock { $0 = handler }
    }

    private func notifyRateChangeIfNeeded(_ changedRate: (accountID: String, bitsPerSecond: Int64)?) async {
        guard let changedRate, let handler = rateChangeHandler.withLock({ $0 }) else { return }
        await handler(changedRate.accountID, changedRate.bitsPerSecond)
    }

    public static func open(directory: URL, authenticationHelpMessage: String? = nil) async throws -> RelayAccessService {
        let pool = NIOThreadPool(numberOfThreads: 1)
        pool.start()
        do {
            let database = try await pool.runIfActive {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                let path = directory.appendingPathComponent("relay-access.sqlite").path
                let database = try RelaySQLite(path: path)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
                try database.installSchema()
                return database
            }
            return RelayAccessService(pool: pool, database: database, authenticationHelpMessage: authenticationHelpMessage)
        } catch {
            try await pool.shutdownGracefully()
            throw error
        }
    }

    public func shutdown() async throws {
        var flushError: (any Error)?
        do {
            try await ledger.shutdownAndFlushAll()
        } catch {
            flushError = error
        }
        let database = database
        try await pool.runIfActive { try database.close() }
        try await pool.shutdownGracefully()
        if let flushError {
            throw flushError
        }
    }

    func flush(account accountID: String) async {
        do {
            try await ledger.flush(accountID: accountID)
        } catch {
            // Best-effort flush on disconnect; remaining bytes stay pending in memory
            // until the next successful flush or shutdown.
        }
    }

    func invalidateCache(accountID: String? = nil, pairID: String? = nil) async {
        await ledger.invalidate(accountID: accountID, pairID: pairID)
        if let accountID {
            await rateLimiter.invalidate(account: accountID)
        } else {
            await rateLimiter.invalidateAll()
        }
    }

    func ledgerFlushCount() async -> Int {
        await ledger.flushTransactionCount
    }

    func accountRateLimitBitsPerSecond(accountID: String) async throws -> Int64 {
        let result = try await ledger.rateLimitBitsPerSecond(accountID: accountID)
        await notifyRateChangeIfNeeded(result.changedRate)
        return result.bitsPerSecond
    }

    func perform<T: Sendable>(_ body: @escaping @Sendable (RelaySQLite) throws -> T) async throws -> T {
        let database = database
        return try await pool.runIfActive { try database.transaction { try body(database) } }
    }

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func newKey() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
    }

    func authenticate(
        _ token: String?,
        pairID: String? = nil,
        role: String? = nil,
        deviceID: String? = nil
    ) async throws -> RelayPrincipal {
        guard let token, (40...128).contains(token.utf8.count) else {
            throw RelayAccessFailure(code: .authenticationRequired, message: "Enter a Relay access key or pair this device again.")
        }
        return try await perform { db in
            let principal = try db.principal(hash: Self.digest(token))
            guard
                pairID == nil || pairID == principal.pairID,
                role == nil || role == principal.role,
                deviceID == nil || deviceID == principal.deviceID else {
                throw RelayAccessFailure(code: .accessDenied, message: "This Relay credential cannot access this device or pairing.")
            }
            try db.requireEnabled(principal.accountID)
            return principal
        }
    }

    func admit(_ principal: RelayPrincipal, bytes: Int, now: Date = Date()) async throws -> RelayQuotaStatus {
        guard bytes >= 0 else { throw RelaySQLite.Failure(description: "Invalid traffic size") }
        let result = try await ledger.admit(principal, bytes: bytes, now: now)
        await notifyRateChangeIfNeeded(result.changedRate)
        return result.status
    }

    func pace(_ principal: RelayPrincipal, bytes: Int) async throws {
        guard bytes >= 0 else { throw RelaySQLite.Failure(description: "Invalid traffic size") }
        // Verify credential, enabled state, and remaining monthly quota before
        // entering the bandwidth queue so exhausted accounts fail immediately
        // without sleeping or charging.
        let initial = try await ledger.checkAllowanceAndRate(principal, bytes: bytes, now: Date())
        await notifyRateChangeIfNeeded(initial.changedRate)
        guard bytes > 0 else { return }
        try await rateLimiter.wait(account: principal.accountID, bytes: bytes, initialRate: initial.sample) {
            let refreshed = try await self.ledger.checkAllowanceAndRate(principal, bytes: bytes, now: Date())
            await self.notifyRateChangeIfNeeded(refreshed.changedRate)
            return refreshed.sample
        }
    }

    public func status(token: String, requireAccount: Bool = false, now: Date = Date()) async throws -> RelayQuotaStatus {
        let hash = Self.digest(token)
        if let cachedAccount = await ledger.cachedAccountID(forCredentialHash: hash) {
            try await ledger.flush(accountID: cachedAccount)
        }
        let resolved: (accountID: String, status: RelayQuotaStatus) = try await perform { db in
            let principal = try db.principal(hash: hash)
            guard !requireAccount || principal.role == "account" else {
                throw RelayAccessFailure(code: .accessDenied, message: "Enter an account access key, not a pairing credential.")
            }
            return try (principal.accountID, db.quota(account: principal.accountID, now: now))
        }
        // If another credential for the same account had unflushed bytes (e.g.
        // host traffic queried via account key), flush once and re-read exact usage.
        if await ledger.hasPendingBytes(accountID: resolved.accountID) {
            try await ledger.flush(accountID: resolved.accountID)
            return try await perform { db in
                let principal = try db.principal(hash: hash)
                guard !requireAccount || principal.role == "account" else {
                    throw RelayAccessFailure(code: .accessDenied, message: "Enter an account access key, not a pairing credential.")
                }
                return try db.quota(account: principal.accountID, now: now)
            }
        }
        return resolved.status
    }

    public func createAccount(name: String, monthlyBytes: Int64, rateLimitBitsPerSecond: Int64 = defaultRateLimitBitsPerSecond) async throws -> RelayAccountKey {
        guard !name.isEmpty, name.utf8.count <= 128, monthlyBytes >= 0, rateLimitBitsPerSecond > 0 else {
            throw RelaySQLite.Failure(description: "Invalid account name, quota or rate limit")
        }
        let key = Self.newKey()
        let account = UUID().uuidString
        return try await perform { db in
            try db.query(
                "INSERT INTO accounts(id,name,monthly_bytes,rate_limit_bps) VALUES(?,?,?,?)",
                [.text(account), .text(name), .integer(monthlyBytes), .integer(rateLimitBitsPerSecond)]
            )
            try db.query(
                "INSERT INTO credentials(hash,account_id,role) VALUES(?,?,'account')",
                [.text(Self.digest(key)), .text(account)]
            )
            return RelayAccountKey(accountID: account, key: key)
        }
    }

    public func accountStatus(account: String, now: Date = Date()) async throws -> RelayQuotaStatus {
        let id = try await perform { db in try db.accountID(account) }
        try await ledger.flush(accountID: id)
        return try await perform { db in try db.quota(account: id, now: now) }
    }

    public func accountConfiguration(account: String) async throws -> RelayAccountConfiguration {
        try await perform { db in
            let id = try db.accountID(account)
            guard
                let row = try db.query("SELECT * FROM accounts WHERE id=?", [.text(id)]).first,
                let name = row["name"], let monthly = row["monthly_bytes"].flatMap(Int64.init),
                let rate = row["rate_limit_bps"].flatMap(Int64.init) else {
                throw RelaySQLite.Failure(description: "Invalid account configuration")
            }
            return RelayAccountConfiguration(accountID: id, name: name, enabled: row["enabled"] == "1", monthlyBytes: monthly, rateLimitBitsPerSecond: rate)
        }
    }

    public func addQuota(
        account: String,
        month: String,
        bytes: Int64,
        requestID: String,
        reason: String,
        now: Date = Date()
    ) async throws -> RelayQuotaStatus {
        guard
            bytes > 0, !requestID.isEmpty, requestID.utf8.count <= 128,
            !reason.isEmpty, reason.utf8.count <= 1_024 else {
            throw RelaySQLite.Failure(description: "Positive quota, request ID and reason are required")
        }
        let start = try RelayBillingPeriod(month: month).start
        let resolvedID = try await perform { db in try db.accountID(account) }
        try await ledger.flush(accountID: resolvedID)
        let result = try await perform { db in
            let account = try db.accountID(account)
            if let row = try db.query("SELECT * FROM adjustments WHERE request_id=?", [.text(requestID)]).first {
                guard
                    row["account_id"] == account, row["period"] == month,
                    row["bytes"] == String(bytes), row["reason"] == reason else {
                    throw RelaySQLite.Failure(description: "Request ID already used with different parameters")
                }
                return try db.quota(account: account, now: start)
            }
            // Only existing adjustment retries may address an old period. This
            // also avoids freezing future base allowances before they take effect.
            guard month == RelayBillingPeriod(now: now).id else {
                throw RelaySQLite.Failure(description: "New top-ups must target the current billing month")
            }
            let status = try db.quota(account: account, now: start)
            guard bytes <= Int64.max - status.totalBytes else {
                throw RelaySQLite.Failure(description: "Quota exceeds integer limit")
            }
            try db.query(
                "INSERT INTO adjustments(request_id,account_id,period,bytes,reason,created_at) VALUES(?,?,?,?,?,?)",
                [
                    .text(requestID),
                    .text(account),
                    .text(month),
                    .integer(bytes),
                    .text(reason),
                    .integer(Int64(now.timeIntervalSince1970)),
                ]
            )
            try db.query(
                "UPDATE usage SET extra_bytes=extra_bytes+? WHERE account_id=? AND period=?",
                [.integer(bytes), .text(account), .text(month)]
            )
            try db.bump(account)
            return try db.quota(account: account, now: start)
        }
        await invalidateCache(accountID: resolvedID)
        return result
    }

    public func setAccount(account: String, enabled: Bool? = nil, monthlyBytes: Int64? = nil, rateLimitBitsPerSecond: Int64? = nil) async throws {
        guard monthlyBytes.map({ $0 >= 0 }) ?? true else { throw RelaySQLite.Failure(description: "Invalid monthly quota") }
        guard rateLimitBitsPerSecond.map({ $0 > 0 }) ?? true else { throw RelaySQLite.Failure(description: "Invalid account rate limit") }
        let resolvedID = try await perform { db in try db.accountID(account) }
        try await ledger.flush(accountID: resolvedID)
        try await perform { db in
            let account = try db.accountID(account)
            if let enabled {
                try db.query("UPDATE accounts SET enabled=? WHERE id=?", [.integer(enabled ? 1 : 0), .text(account)])
            }
            if let monthlyBytes {
                // Freeze this month's original base before changing the next-month setting.
                _ = try db.quota(account: account, now: Date())
                try db.query("UPDATE accounts SET monthly_bytes=? WHERE id=?", [.integer(monthlyBytes), .text(account)])
            }
            if let rateLimitBitsPerSecond {
                try db.query("UPDATE accounts SET rate_limit_bps=? WHERE id=?", [.integer(rateLimitBitsPerSecond), .text(account)])
            }
            try db.bump(account)
        }
        await invalidateCache(accountID: resolvedID)
        if let rateLimitBitsPerSecond {
            await ledger.recordNotifiedRate(accountID: resolvedID, bitsPerSecond: rateLimitBitsPerSecond)
            await notifyRateChangeIfNeeded((resolvedID, rateLimitBitsPerSecond))
        }
    }

    public func rotateKey(account: String, revokePairs: Bool = false) async throws -> RelayAccountKey {
        let key = Self.newKey()
        let resolvedID = try await perform { db in try db.accountID(account) }
        try await ledger.flush(accountID: resolvedID)
        let result = try await perform { db in
            let account = try db.accountID(account)
            try db.query(revokePairs ? "DELETE FROM credentials WHERE account_id=?" : "DELETE FROM credentials WHERE account_id=? AND role='account'", [.text(account)])
            try db.query(
                "INSERT INTO credentials(hash,account_id,role) VALUES(?,?,'account')",
                [.text(Self.digest(key)), .text(account)]
            )
            try db.bump(account)
            return RelayAccountKey(accountID: account, key: key)
        }
        await invalidateCache(accountID: resolvedID)
        return result
    }

    public func revokePair(_ pairID: String) async throws {
        try await perform { db in
            try db.query("DELETE FROM credentials WHERE pair_id=?", [.text(pairID)])
        }
        await invalidateCache(pairID: pairID)
    }
}

/// In-memory hard-enforced quota ledger with batched additive SQLite flushes.
/// Keeps monthly limits exact to the byte while collapsing per-chunk fsyncs
/// into single additive `UPDATE usage SET used_bytes = used_bytes + ?` writes
/// triggered at 1 MiB, 500 ms, quota exhaustion, status queries, disconnect,
/// or shutdown.
private actor UsageLedger {
    private struct PeriodKey: Hashable {
        let accountID: String
        let period: String
    }

    private struct AccountSnapshot {
        var accountName: String
        var enabled: Bool
        var rateLimitBitsPerSecond: Int64
        var revision: Int64
        var refreshedAt: ContinuousClock.Instant
    }

    private struct PeriodState {
        var resetsAt: Date
        var baseBytes: Int64
        var extraBytes: Int64
        var persistedUsedBytes: Int64
        var flushingBytes: Int64 = 0
        var pendingBytes: Int64 = 0
        var firstPendingAt: ContinuousClock.Instant?
        var refreshedAt: ContinuousClock.Instant
        var hasWriteFailure = false
        var consecutiveFlushFailures = 0

        var totalBytes: Int64 {
            baseBytes + extraBytes
        }

        var effectiveUsedBytes: Int64 {
            persistedUsedBytes + flushingBytes + pendingBytes
        }

        var remainingBytes: Int64 {
            max(0, totalBytes - effectiveUsedBytes)
        }
    }

    private struct CredentialEntry {
        let principal: RelayPrincipal
        let expiresAt: ContinuousClock.Instant
    }

    private struct ReloadedAccount: Sendable {
        let status: RelayQuotaStatus
        let rateLimitBitsPerSecond: Int64
    }

    private let pool: NIOThreadPool
    private let database: RelaySQLite
    private var accounts: [String: AccountSnapshot] = [:]
    private var periods: [PeriodKey: PeriodState] = [:]
    private var credentials: [String: CredentialEntry] = [:]
    private var activeFlushes: [PeriodKey: (id: UUID, task: Task<Void, any Error>)] = [:]
    private var flushTimers: [PeriodKey: Task<Void, Never>] = [:]
    private var lastObservedRates: [String: Int64] = [:]
    private var pendingRateChanges: [String: Int64] = [:]
    private var isShutDown = false
    private(set) var flushTransactionCount = 0

    init(pool: NIOThreadPool, database: RelaySQLite) {
        self.pool = pool
        self.database = database
    }

    func recordNotifiedRate(accountID: String, bitsPerSecond: Int64) {
        lastObservedRates[accountID] = bitsPerSecond
        pendingRateChanges.removeValue(forKey: accountID)
    }

    private func takePendingRateChange(accountID: String) -> (accountID: String, bitsPerSecond: Int64)? {
        guard let rate = pendingRateChanges.removeValue(forKey: accountID) else { return nil }
        return (accountID, rate)
    }

    func cachedAccountID(forCredentialHash hash: String) -> String? {
        credentials[hash]?.principal.accountID
    }

    func hasPendingBytes(accountID: String) -> Bool {
        periods.contains { $0.key.accountID == accountID && ($0.value.pendingBytes > 0 || $0.value.flushingBytes > 0) }
    }

    func rateLimitBitsPerSecond(accountID: String) async throws -> (bitsPerSecond: Int64, changedRate: (accountID: String, bitsPerSecond: Int64)?) {
        let now = ContinuousClock.now
        if let account = accounts[accountID], now - account.refreshedAt < RelayAccessService.cacheTTL {
            return (account.rateLimitBitsPerSecond, takePendingRateChange(accountID: accountID))
        }
        let reloaded = try await loadAccountAndQuota(accountID: accountID, now: Date())
        applyReloaded(reloaded, accountID: accountID, at: ContinuousClock.now)
        return (reloaded.rateLimitBitsPerSecond, takePendingRateChange(accountID: accountID))
    }

    func checkAllowanceAndRate(
        _ principal: RelayPrincipal,
        bytes: Int,
        now: Date
    ) async throws -> (sample: RelayAccountRateLimiter.RateSample, changedRate: (accountID: String, bitsPerSecond: Int64)?) {
        try requireActive()
        let period = RelayBillingPeriod(now: now)
        let key = PeriodKey(accountID: principal.accountID, period: period.id)
        var changedRate = try await ensureFresh(principal: principal, key: key, now: now, forceReload: false)
        try requireActive()
        if periods[key]?.hasWriteFailure == true {
            if let recovered = try await recoverWriteFailure(key: key, now: now) {
                changedRate = recovered
            }
            try requireActive()
        }
        guard let account = accounts[principal.accountID], let state = periods[key] else {
            throw RelaySQLite.Failure(description: "Invalid Relay account state")
        }
        guard account.enabled else {
            throw RelayAccessFailure(code: .accountDisabled, message: "This Relay account is disabled. Contact the administrator.")
        }
        if Int64(bytes) > state.remainingBytes {
            // Reconcile against SQLite before rejecting in case an out-of-process
            // admin command added quota within the 1s TTL window.
            try await flush(key: key)
            if let reloaded = try await ensureFresh(principal: principal, key: key, now: now, forceReload: true) {
                changedRate = reloaded
            }
            try requireActive()
            guard let freshAccount = accounts[principal.accountID], let freshState = periods[key] else {
                throw RelaySQLite.Failure(description: "Invalid Relay account state")
            }
            guard freshAccount.enabled else {
                throw RelayAccessFailure(code: .accountDisabled, message: "This Relay account is disabled. Contact the administrator.")
            }
            guard Int64(bytes) <= freshState.remainingBytes else {
                throw RelayAccessFailure(
                    code: .quotaExceeded,
                    message: "Relay traffic quota is insufficient. Add quota or wait for the monthly reset.",
                    quota: quotaStatus(accountID: principal.accountID, period: period.id, account: freshAccount, state: freshState),
                    requiredBytes: Int64(bytes)
                )
            }
            return (
                .init(bitsPerSecond: freshAccount.rateLimitBitsPerSecond, expiresAt: freshAccount.refreshedAt + RelayAccessService.cacheTTL),
                takePendingRateChange(accountID: principal.accountID) ?? changedRate
            )
        }
        return (
            .init(bitsPerSecond: account.rateLimitBitsPerSecond, expiresAt: account.refreshedAt + RelayAccessService.cacheTTL),
            takePendingRateChange(accountID: principal.accountID) ?? changedRate
        )
    }

    func admit(
        _ principal: RelayPrincipal,
        bytes: Int,
        now: Date
    ) async throws -> (status: RelayQuotaStatus, changedRate: (accountID: String, bitsPerSecond: Int64)?) {
        try requireActive()
        let period = RelayBillingPeriod(now: now)
        let key = PeriodKey(accountID: principal.accountID, period: period.id)
        var changedRate = try await ensureFresh(principal: principal, key: key, now: now, forceReload: false)
        try requireActive()

        if bytes == 0 {
            if periods[key]?.hasWriteFailure == true {
                if let recovered = try await recoverWriteFailure(key: key, now: now) {
                    changedRate = recovered
                }
                try requireActive()
            }
            if let state = periods[key], state.remainingBytes == 0 {
                try await flush(key: key)
                if let reloaded = try await ensureFresh(principal: principal, key: key, now: now, forceReload: true) {
                    changedRate = reloaded
                }
                try requireActive()
            }
            guard let account = accounts[principal.accountID], let state = periods[key] else {
                throw RelaySQLite.Failure(description: "Invalid Relay account state")
            }
            guard account.enabled else {
                throw RelayAccessFailure(code: .accountDisabled, message: "This Relay account is disabled. Contact the administrator.")
            }
            return (quotaStatus(accountID: principal.accountID, period: period.id, account: account, state: state), changedRate)
        }

        // Loop to reconcile concurrent flushes, write-failure recovery, and
        // out-of-process top-ups (reloaded at most once after apparent exhaustion).
        var reloadedAfterExhaustion = false
        while true {
            try requireActive()
            if periods[key]?.hasWriteFailure == true {
                if let recovered = try await recoverWriteFailure(key: key, now: now) {
                    changedRate = recovered
                }
                continue
            }
            guard let account = accounts[principal.accountID], var state = periods[key] else {
                throw RelaySQLite.Failure(description: "Invalid Relay account state")
            }
            guard account.enabled else {
                throw RelayAccessFailure(code: .accountDisabled, message: "This Relay account is disabled. Contact the administrator.")
            }
            let charge = Int64(bytes)
            if charge <= state.remainingBytes {
                let clockNow = ContinuousClock.now
                let projectedPending = state.pendingBytes + charge
                let reachedZero = charge == state.remainingBytes
                let hitByteThreshold = projectedPending >= RelayAccessService.flushByteThreshold
                let hitTimeThreshold = state.firstPendingAt.map { clockNow - $0 >= RelayAccessService.flushTimeThreshold } ?? false
                if reachedZero || hitByteThreshold || hitTimeThreshold {
                    // Wait for any in-flight flush before starting a synchronous commit
                    // so uncommitted bytes are never rolled into another flush or
                    // charged if SQLite rolls back.
                    if let running = activeFlushes[key]?.task {
                        try await running.value
                        continue
                    }
                    try await flushOnce(key: key, uncommittedBytes: charge)
                    if let updatedAccount = accounts[principal.accountID], let updatedState = periods[key] {
                        return (
                            quotaStatus(accountID: principal.accountID, period: period.id, account: updatedAccount, state: updatedState),
                            changedRate ?? consumePendingRateChange(accountID: principal.accountID, account: updatedAccount)
                        )
                    }
                    return (quotaStatus(accountID: principal.accountID, period: period.id, account: account, state: state), changedRate)
                }
                state.pendingBytes = projectedPending
                if state.firstPendingAt == nil {
                    state.firstPendingAt = clockNow
                }
                periods[key] = state
                scheduleFlushTimer(for: key)
                return (quotaStatus(accountID: principal.accountID, period: period.id, account: account, state: state), changedRate)
            }
            if !reloadedAfterExhaustion {
                reloadedAfterExhaustion = true
                try await flush(key: key)
                if let reloaded = try await ensureFresh(principal: principal, key: key, now: now, forceReload: true) {
                    changedRate = reloaded
                }
                continue
            }
            throw RelayAccessFailure(
                code: .quotaExceeded,
                message: "Relay traffic quota is insufficient. Add quota or wait for the monthly reset.",
                quota: quotaStatus(accountID: principal.accountID, period: period.id, account: account, state: state),
                requiredBytes: charge
            )
        }
    }

    func flush(accountID: String) async throws {
        let matchingKeys = periods.keys.filter { $0.accountID == accountID }
        for key in matchingKeys {
            try await flush(key: key)
        }
    }

    func shutdownAndFlushAll() async throws {
        isShutDown = true
        for timer in flushTimers.values {
            timer.cancel()
        }
        flushTimers.removeAll()
        var firstError: (any Error)?
        var failedKeys: Set<PeriodKey> = []
        // Drain every active flush and every committed pending byte across all
        // periods. `requireActive()` prevents any new admissions once `isShutDown`
        // is set, so this loop always terminates.
        while true {
            let remainingKeys = periods.compactMap { key, state -> PeriodKey? in
                guard !failedKeys.contains(key) else { return nil }
                return (state.pendingBytes > 0 || state.flushingBytes > 0 || activeFlushes[key] != nil) ? key : nil
            }
            guard !remainingKeys.isEmpty else { break }
            for key in remainingKeys {
                do {
                    try await flush(key: key)
                } catch {
                    failedKeys.insert(key)
                    if firstError == nil {
                        firstError = error
                    }
                }
            }
        }
        if let firstError {
            throw firstError
        }
    }

    func invalidate(accountID: String?, pairID: String?) {
        if let accountID {
            accounts.removeValue(forKey: accountID)
            for key in Array(periods.keys) where key.accountID == accountID {
                if let state = periods[key], state.pendingBytes == 0, state.flushingBytes == 0, !state.hasWriteFailure {
                    periods.removeValue(forKey: key)
                } else {
                    periods[key]?.refreshedAt = ContinuousClock.now - RelayAccessService.cacheTTL - .seconds(1)
                }
            }
            credentials = credentials.filter { $0.value.principal.accountID != accountID }
        } else if let pairID {
            credentials = credentials.filter { $0.value.principal.pairID != pairID }
        } else {
            accounts.removeAll()
            credentials.removeAll()
            for key in Array(periods.keys) {
                if let state = periods[key], state.pendingBytes == 0, state.flushingBytes == 0, !state.hasWriteFailure {
                    periods.removeValue(forKey: key)
                } else {
                    periods[key]?.refreshedAt = ContinuousClock.now - RelayAccessService.cacheTTL - .seconds(1)
                }
            }
        }
    }

    private func requireActive() throws {
        guard !isShutDown else {
            throw RelayAccessFailure(
                code: .unavailable,
                message: "Relay quota storage is unavailable. Please try again later."
            )
        }
    }

    private func recoverWriteFailure(key: PeriodKey, now: Date) async throws -> (accountID: String, bitsPerSecond: Int64)? {
        try await flush(key: key)
        if periods[key]?.hasWriteFailure == true {
            try await flushOnce(key: key, uncommittedBytes: 0, forceWriteProbe: true)
        }
        if periods[key] == nil {
            let reloaded = try await loadAccountAndQuota(accountID: key.accountID, now: now)
            return applyReloaded(reloaded, accountID: key.accountID, at: ContinuousClock.now)
        }
        return accounts[key.accountID].flatMap { consumePendingRateChange(accountID: key.accountID, account: $0) }
    }

    private func ensureFresh(
        principal: RelayPrincipal,
        key: PeriodKey,
        now: Date,
        forceReload: Bool
    ) async throws -> (accountID: String, bitsPerSecond: Int64)? {
        try requireActive()
        let clockNow = ContinuousClock.now
        let credentialFresh = !forceReload && credentials[principal.credentialHash].map { entry in
            clockNow < entry.expiresAt && Self.principalsMatch(entry.principal, principal)
        } == true
        let accountFresh = !forceReload && accounts[principal.accountID].map {
            clockNow - $0.refreshedAt < RelayAccessService.cacheTTL
        } == true
        let periodFresh = !forceReload && periods[key].map {
            clockNow - $0.refreshedAt < RelayAccessService.cacheTTL
        } == true
        guard !(credentialFresh && accountFresh && periodFresh) else { return nil }

        // If switching away from an older billing period with unflushed bytes, flush it first.
        for existingKey in Array(periods.keys) where existingKey.accountID == principal.accountID && existingKey != key {
            if let existing = periods[existingKey], existing.pendingBytes > 0 || existing.flushingBytes > 0 {
                try await flush(key: existingKey)
            }
        }
        // Wait for any in-flight flush on this period so persistedUsedBytes and
        // flushingBytes cannot overlap when reloading from SQLite.
        if let running = activeFlushes[key]?.task {
            try await running.value
        }
        try requireActive()

        let reloaded: (principal: RelayPrincipal, account: ReloadedAccount) = try await runDB { db in
            let current = try db.principal(hash: principal.credentialHash)
            guard Self.principalsMatch(current, principal) else {
                throw RelayAccessFailure(code: .accessDenied, message: "Relay credential changed. Pair this device again.")
            }
            let status = try db.quota(account: current.accountID, now: now)
            guard
                let row = try db.query("SELECT rate_limit_bps FROM accounts WHERE id=?", [.text(current.accountID)]).first,
                let rate = row["rate_limit_bps"].flatMap(Int64.init), rate > 0 else {
                throw RelaySQLite.Failure(description: "Invalid account rate limit")
            }
            return (current, ReloadedAccount(status: status, rateLimitBitsPerSecond: rate))
        }
        try requireActive()
        let refreshedAt = ContinuousClock.now
        credentials[principal.credentialHash] = CredentialEntry(
            principal: reloaded.principal,
            expiresAt: refreshedAt + RelayAccessService.cacheTTL
        )
        return applyReloaded(reloaded.account, accountID: principal.accountID, at: refreshedAt)
    }

    private func loadAccountAndQuota(accountID: String, now: Date) async throws -> ReloadedAccount {
        try await runDB { db in
            let status = try db.quota(account: accountID, now: now)
            guard
                let row = try db.query("SELECT rate_limit_bps FROM accounts WHERE id=?", [.text(accountID)]).first,
                let rate = row["rate_limit_bps"].flatMap(Int64.init), rate > 0 else {
                throw RelaySQLite.Failure(description: "Invalid account rate limit")
            }
            return ReloadedAccount(status: status, rateLimitBitsPerSecond: rate)
        }
    }

    @discardableResult
    private func applyReloaded(
        _ reloaded: ReloadedAccount,
        accountID: String,
        at refreshedAt: ContinuousClock.Instant
    ) -> (accountID: String, bitsPerSecond: Int64)? {
        let status = reloaded.status
        accounts[accountID] = AccountSnapshot(
            accountName: status.accountName,
            enabled: status.enabled,
            rateLimitBitsPerSecond: reloaded.rateLimitBitsPerSecond,
            revision: status.revision,
            refreshedAt: refreshedAt
        )
        let key = PeriodKey(accountID: accountID, period: status.period)
        var periodState = periods[key] ?? PeriodState(
            resetsAt: status.resetsAt,
            baseBytes: status.baseBytes,
            extraBytes: status.extraBytes,
            persistedUsedBytes: status.usedBytes,
            refreshedAt: refreshedAt
        )
        periodState.resetsAt = status.resetsAt
        periodState.baseBytes = status.baseBytes
        periodState.extraBytes = status.extraBytes
        periodState.persistedUsedBytes = status.usedBytes
        periodState.refreshedAt = refreshedAt
        periods[key] = periodState
        let previousRate = lastObservedRates[accountID]
        lastObservedRates[accountID] = reloaded.rateLimitBitsPerSecond
        if let previousRate, previousRate != reloaded.rateLimitBitsPerSecond {
            pendingRateChanges[accountID] = reloaded.rateLimitBitsPerSecond
            return (accountID, reloaded.rateLimitBitsPerSecond)
        }
        return nil
    }

    private func consumePendingRateChange(
        accountID: String,
        account: AccountSnapshot
    ) -> (accountID: String, bitsPerSecond: Int64)? {
        if let pending = takePendingRateChange(accountID: accountID) {
            return pending
        }
        let previousRate = lastObservedRates[accountID]
        lastObservedRates[accountID] = account.rateLimitBitsPerSecond
        if let previousRate, previousRate != account.rateLimitBitsPerSecond {
            return (accountID, account.rateLimitBitsPerSecond)
        }
        return nil
    }

    private func scheduleFlushTimer(for key: PeriodKey, delay: Duration = RelayAccessService.flushTimeThreshold) {
        guard !isShutDown, flushTimers[key] == nil else { return }
        flushTimers[key] = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.handleFlushTimerFired(for: key)
        }
    }

    private func handleFlushTimerFired(for key: PeriodKey) async {
        flushTimers[key] = nil
        do {
            try await flushOnce(key: key)
        } catch {
            // `restoreFailedFlush` already re-arms a bounded retry timer if bytes remain.
        }
    }

    private static func retryDelay(failures: Int) -> Duration {
        switch failures {
        case ...1: RelayAccessService.flushTimeThreshold
        case 2: .seconds(1)
        case 3: .seconds(2)
        default: .seconds(5)
        }
    }

    /// Drains all in-flight and pending bytes for `key` to SQLite before returning.
    private func flush(key: PeriodKey) async throws {
        while true {
            if let running = activeFlushes[key]?.task {
                try await running.value
                continue
            }
            guard let state = periods[key], state.pendingBytes > 0 else { return }
            try await flushOnce(key: key)
        }
    }

    /// Persists the current pending delta (plus optional `uncommittedBytes` from
    /// a synchronous admission caller) in a single additive SQLite transaction.
    /// On rollback, only previously committed `pendingBytes` are restored;
    /// `uncommittedBytes` are discarded so rejected requests are never billed.
    private func flushOnce(key: PeriodKey, uncommittedBytes: Int64 = 0, forceWriteProbe: Bool = false) async throws {
        if let running = activeFlushes[key]?.task {
            try await running.value
        }
        guard var state = periods[key] else { return }
        let committedDelta = state.pendingBytes
        let totalDelta = committedDelta + uncommittedBytes
        guard totalDelta > 0 || forceWriteProbe else { return }
        flushTimers[key]?.cancel()
        flushTimers[key] = nil

        state.pendingBytes = 0
        state.flushingBytes += totalDelta
        state.firstPendingAt = nil
        periods[key] = state

        let resetsAt = state.resetsAt
        let periodDate = resetsAt.addingTimeInterval(-1)
        let flushID = UUID()
        let task = Task<Void, any Error> {
            let reloaded: ReloadedAccount
            do {
                reloaded = try await self.runDB { db in
                    try db.query(
                        "UPDATE usage SET used_bytes=used_bytes+? WHERE account_id=? AND period=?",
                        [.integer(totalDelta), .text(key.accountID), .text(key.period)]
                    )
                    try db.bump(key.accountID)
                    let status = try db.quota(account: key.accountID, now: periodDate)
                    guard
                        let row = try db.query("SELECT rate_limit_bps FROM accounts WHERE id=?", [.text(key.accountID)]).first,
                        let rate = row["rate_limit_bps"].flatMap(Int64.init), rate > 0 else {
                        throw RelaySQLite.Failure(description: "Invalid account rate limit")
                    }
                    return ReloadedAccount(status: status, rateLimitBitsPerSecond: rate)
                }
            } catch {
                self.restoreFailedFlush(key: key, flushID: flushID, committedDelta: committedDelta, totalDelta: totalDelta)
                throw error
            }
            self.completeFlush(key: key, flushID: flushID, totalDelta: totalDelta, reloaded: reloaded)
        }
        activeFlushes[key] = (id: flushID, task: task)
        defer {
            if activeFlushes[key]?.id == flushID {
                activeFlushes.removeValue(forKey: key)
            }
        }
        try await task.value
        if let remaining = periods[key], remaining.pendingBytes > 0 {
            scheduleFlushTimer(for: key)
        }
    }

    private func completeFlush(key: PeriodKey, flushID: UUID, totalDelta: Int64, reloaded: ReloadedAccount) {
        if activeFlushes[key]?.id == flushID {
            activeFlushes.removeValue(forKey: key)
        }
        flushTransactionCount += 1
        if var state = periods[key] {
            state.flushingBytes = max(0, state.flushingBytes - totalDelta)
            state.hasWriteFailure = false
            state.consecutiveFlushFailures = 0
            periods[key] = state
        }
        applyReloaded(reloaded, accountID: key.accountID, at: ContinuousClock.now)
    }

    private func restoreFailedFlush(key: PeriodKey, flushID: UUID, committedDelta: Int64, totalDelta: Int64) {
        if activeFlushes[key]?.id == flushID {
            activeFlushes.removeValue(forKey: key)
        }
        if var state = periods[key] {
            state.flushingBytes = max(0, state.flushingBytes - totalDelta)
            state.pendingBytes += committedDelta
            state.hasWriteFailure = true
            state.consecutiveFlushFailures = min(state.consecutiveFlushFailures + 1, 10)
            if state.pendingBytes > 0, state.firstPendingAt == nil {
                state.firstPendingAt = ContinuousClock.now
            }
            periods[key] = state
            if !isShutDown, state.pendingBytes > 0 {
                scheduleFlushTimer(for: key, delay: Self.retryDelay(failures: state.consecutiveFlushFailures))
            }
        }
    }

    private func runDB<T: Sendable>(_ body: @escaping @Sendable (RelaySQLite) throws -> T) async throws -> T {
        let database = database
        return try await pool.runIfActive { try database.transaction { try body(database) } }
    }

    private func quotaStatus(
        accountID: String,
        period: String,
        account: AccountSnapshot,
        state: PeriodState
    ) -> RelayQuotaStatus {
        RelayQuotaStatus(
            accountID: accountID,
            accountName: account.accountName,
            enabled: account.enabled,
            period: period,
            resetsAt: state.resetsAt,
            baseBytes: state.baseBytes,
            extraBytes: state.extraBytes,
            usedBytes: state.effectiveUsedBytes,
            revision: account.revision
        )
    }

    private static func principalsMatch(_ lhs: RelayPrincipal, _ rhs: RelayPrincipal) -> Bool {
        lhs.accountID == rhs.accountID
            && lhs.pairID == rhs.pairID
            && lhs.role == rhs.role
            && lhs.deviceID == rhs.deviceID
    }
}

struct RelayBillingPeriod {
    let id: String
    let start: Date
    let end: Date

    init(now: Date) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3_600)!
        let interval = calendar.dateInterval(of: .month, for: now)!
        let parts = calendar.dateComponents([.year, .month], from: interval.start)
        self.id = String(format: "%04d-%02d", parts.year!, parts.month!)
        self.start = interval.start
        self.end = interval.end
    }

    init(month: String) throws {
        let parts = month.split(separator: "-", omittingEmptySubsequences: false)
        guard
            parts.count == 2, let year = Int(parts[0]), (1_970...9_999).contains(year),
            let number = Int(parts[1]), (1...12).contains(number) else {
            throw RelaySQLite.Failure(description: "Month must be YYYY-MM")
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3_600)!
        guard let date = calendar.date(from: DateComponents(year: year, month: number, day: 1)) else {
            throw RelaySQLite.Failure(description: "Invalid month")
        }
        self.init(now: date)
        guard id == month else { throw RelaySQLite.Failure(description: "Month must be YYYY-MM") }
    }
}

extension RelaySQLite {
    func installSchema() throws {
        try transaction {
            guard
                let rawVersion = try query("PRAGMA user_version").first?["user_version"],
                let version = Int(rawVersion),
                (0...5).contains(version) else {
                throw Failure(description: "Unsupported Relay database schema")
            }
            try query("CREATE TABLE IF NOT EXISTS accounts(id TEXT PRIMARY KEY,name TEXT NOT NULL UNIQUE,enabled INTEGER NOT NULL DEFAULT 1,monthly_bytes INTEGER NOT NULL CHECK(monthly_bytes>=0),revision INTEGER NOT NULL DEFAULT 0)")
            try query("CREATE TABLE IF NOT EXISTS credentials(hash TEXT PRIMARY KEY,account_id TEXT NOT NULL REFERENCES accounts(id),pair_id TEXT,role TEXT NOT NULL CHECK(role IN ('account','host','viewer')),device_id TEXT)")
            try query("CREATE TABLE IF NOT EXISTS access_pairs(id TEXT PRIMARY KEY,account_id TEXT NOT NULL REFERENCES accounts(id),code_hash TEXT UNIQUE,expires_at INTEGER NOT NULL,registration TEXT NOT NULL,pair_json TEXT)")
            try query("CREATE TABLE IF NOT EXISTS usage(account_id TEXT NOT NULL REFERENCES accounts(id),period TEXT NOT NULL,base_bytes INTEGER NOT NULL CHECK(base_bytes>=0),extra_bytes INTEGER NOT NULL DEFAULT 0 CHECK(extra_bytes>=0),used_bytes INTEGER NOT NULL DEFAULT 0 CHECK(used_bytes>=0 AND used_bytes<=base_bytes+extra_bytes),PRIMARY KEY(account_id,period))")
            try query("CREATE TABLE IF NOT EXISTS adjustments(request_id TEXT PRIMARY KEY,account_id TEXT NOT NULL REFERENCES accounts(id),period TEXT NOT NULL,bytes INTEGER NOT NULL CHECK(bytes>0),reason TEXT NOT NULL,created_at INTEGER NOT NULL)")
            if version < 2 {
                try query("ALTER TABLE accounts ADD COLUMN rate_limit_bps INTEGER NOT NULL DEFAULT 2500000 CHECK(rate_limit_bps>0)")
            }
            if version < 4 {
                // Retired trial Project tables (unreleased) are dropped cleanly without touching
                // accounts, credentials, access_pairs, usage, or adjustments.
                try query("DROP TABLE IF EXISTS project_members")
                try query("DROP TABLE IF EXISTS projects")
                try query("DROP TABLE IF EXISTS account_project_meta")
                try query("CREATE TABLE IF NOT EXISTS account_room_meta(account_id TEXT PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,revision INTEGER NOT NULL DEFAULT 0 CHECK(revision>=0))")
                try query("CREATE TABLE IF NOT EXISTS rooms(id TEXT PRIMARY KEY,account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,name TEXT NOT NULL,description TEXT,emoji TEXT,color TEXT,pinned INTEGER NOT NULL DEFAULT 0 CHECK(pinned IN (0,1)),notes_host_id TEXT,sort_order INTEGER NOT NULL DEFAULT 0,revision INTEGER NOT NULL DEFAULT 1 CHECK(revision>=1),created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL,tab_layout_json TEXT)")
                try query("CREATE INDEX IF NOT EXISTS idx_rooms_account_order ON rooms(account_id,sort_order,created_at)")
                try query("CREATE TABLE IF NOT EXISTS room_members(account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,room_id TEXT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE,host_id TEXT NOT NULL,pane_id TEXT NOT NULL,sort_order INTEGER NOT NULL DEFAULT 0,added_at INTEGER NOT NULL,PRIMARY KEY(account_id,host_id,pane_id))")
                try query("CREATE INDEX IF NOT EXISTS idx_room_members_room ON room_members(room_id,sort_order,added_at)")
            }
            if version < 5 {
                let columns = try query("PRAGMA table_info(rooms)").compactMap { $0["name"] }
                if !columns.contains("tab_layout_json") {
                    try query("ALTER TABLE rooms ADD COLUMN tab_layout_json TEXT")
                }
            }
            try query("PRAGMA user_version=5")
        }
    }

    func principal(hash: String) throws -> RelayPrincipal {
        guard
            let row = try query("SELECT * FROM credentials WHERE hash=?", [.text(hash)]).first,
            let account = row["account_id"], let role = row["role"] else {
            throw RelayAccessFailure(code: .authenticationRequired, message: "Relay credential expired or was revoked. Authenticate or pair again.")
        }
        if let pair = row["pair_id"] {
            guard
                let record = try query("SELECT * FROM access_pairs WHERE id=?", [.text(pair)]).first,
                record["account_id"] == account,
                record["pair_json"] != nil || (role == "host" && (Int64(record["expires_at"] ?? "") ?? 0) > Int64(Date().timeIntervalSince1970)) else {
                throw RelayAccessFailure(code: .accessDenied, message: "Pairing is invalid or expired. Pair this device again.")
            }
        }
        return RelayPrincipal(credentialHash: hash, accountID: account, pairID: row["pair_id"], role: role, deviceID: row["device_id"])
    }

    func accountID(_ identifier: String) throws -> String {
        guard let id = try query("SELECT id FROM accounts WHERE id=? OR name=?", [.text(identifier), .text(identifier)]).first?["id"] else {
            throw Failure(description: "Unknown Relay account")
        }
        return id
    }

    func allowance(_ principal: RelayPrincipal, bytes: Int, now: Date) throws -> RelayQuotaStatus {
        let current = try self.principal(hash: principal.credentialHash)
        guard
            current.accountID == principal.accountID, current.pairID == principal.pairID,
            current.role == principal.role, current.deviceID == principal.deviceID else {
            throw RelayAccessFailure(code: .accessDenied, message: "Relay credential changed. Pair this device again.")
        }
        try requireEnabled(current.accountID)
        let status = try quota(account: current.accountID, now: now)
        guard Int64(bytes) <= status.remainingBytes else {
            throw RelayAccessFailure(
                code: .quotaExceeded,
                message: "Relay traffic quota is insufficient. Add quota or wait for the monthly reset.",
                quota: status,
                requiredBytes: Int64(bytes)
            )
        }
        return status
    }

    func requireEnabled(_ account: String) throws {
        guard try query("SELECT enabled FROM accounts WHERE id=?", [.text(account)]).first?["enabled"] == "1" else {
            throw RelayAccessFailure(code: .accountDisabled, message: "This Relay account is disabled. Contact the administrator.")
        }
    }

    func bump(_ account: String) throws {
        try query("UPDATE accounts SET revision=revision+1 WHERE id=?", [.text(account)])
    }

    func quota(account: String, now: Date) throws -> RelayQuotaStatus {
        let period = RelayBillingPeriod(now: now)
        guard
            let row = try query("SELECT * FROM accounts WHERE id=?", [.text(account)]).first,
            let name = row["name"], let monthly = row["monthly_bytes"].flatMap(Int64.init),
            let revision = row["revision"].flatMap(Int64.init) else { throw Failure(description: "Invalid Relay account") }
        try query("INSERT OR IGNORE INTO usage(account_id,period,base_bytes) VALUES(?,?,?)", [.text(account), .text(period.id), .integer(monthly)])
        guard
            let usage = try query("SELECT * FROM usage WHERE account_id=? AND period=?", [.text(account), .text(period.id)]).first,
            let base = usage["base_bytes"].flatMap(Int64.init), let extra = usage["extra_bytes"].flatMap(Int64.init),
            let used = usage["used_bytes"].flatMap(Int64.init) else { throw Failure(description: "Invalid Relay usage") }
        return RelayQuotaStatus(
            accountID: account,
            accountName: name,
            enabled: row["enabled"] == "1",
            period: period.id,
            resetsAt: period.end,
            baseBytes: base,
            extraBytes: extra,
            usedBytes: used,
            revision: revision
        )
    }
}
