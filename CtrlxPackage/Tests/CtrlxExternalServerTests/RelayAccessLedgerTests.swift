import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxExternalServerLib

@Suite("Relay access ledger")
struct RelayAccessLedgerTests {
    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-relay-quota-\(UUID().uuidString)")
    }

    @Test("Separate database handles serialize top-ups with traffic and monthly settings preserve the current snapshot")
    func administratorAndRelay() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let relay = try await RelayAccessService.open(directory: directory)
        let admin = try await RelayAccessService.open(directory: directory)
        let key = try await admin.createAccount(name: "alice", monthlyBytes: 100)
        let caller = try await relay.authenticate(key.key)
        _ = try await relay.admit(caller, bytes: 90)
        let current = try await relay.status(token: key.key)
        _ = try await admin.addQuota(account: "alice", month: current.period, bytes: 100, requestID: "support", reason: "test")
        _ = try await relay.admit(caller, bytes: 100)
        try await admin.setAccount(account: "alice", monthlyBytes: 500)
        #expect(try await relay.status(token: key.key).baseBytes == 100)
        #expect(try await relay.status(token: key.key).remainingBytes == 10)
        #expect(try await relay.status(token: key.key, now: current.resetsAt).baseBytes == 500)
        try await admin.shutdown()
        try await relay.shutdown()
    }

    @Test("The local admin entry point creates accounts and retries a top-up without duplicating it")
    func adminCommands() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let env = ["DATA_DIRECTORY": directory.path]
        let output = try await RelayAdmin.run(arguments: ["account", "create", "--name", "alice", "--monthly-quota", "1KiB"], environment: env)
        let key = try JSONDecoder().decode(RelayAccountKey.self, from: Data(output.utf8))
        let command = [
            "quota",
            "add",
            "--account",
            "alice",
            "--month",
            RelayBillingPeriod(now: Date()).id,
            "--amount",
            "2KiB",
            "--request-id",
            "once",
            "--reason",
            "test",
        ]
        for _ in 0..<2 {
            _ = try await RelayAdmin.run(arguments: command, environment: env)
        }
        let store = try await RelayAccessService.open(directory: directory)
        #expect(try await store.status(token: key.key).remainingBytes == 3_072)
        #expect(throws: (any Error).self) { try RelayAdmin.parseBytes("9223372036854775807GiB") }
        #expect(throws: (any Error).self) { try RelayAdmin.parseBytes("-1") }
        try await store.shutdown()
    }

    @Test("Concurrent sockets share one durable allowance")
    func sharedAllowance() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await RelayAccessService.open(directory: directory)
        let key = try await store.createAccount(name: "shared", monthlyBytes: 1_000)
        let principal = try await store.authenticate(key.key, role: "account")
        let accepted = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<40 {
                group.addTask {
                    do { _ = try await store.admit(principal, bytes: 100)
                        return true
                    } catch let failure as RelayAccessFailure { return failure.code != .quotaExceeded }
                    catch { return true }
                }
            }
            var accepted = 0
            for await result in group {
                if result {
                    accepted += 1
                }
            }
            return accepted
        }
        #expect(accepted == 10)
        #expect(try await store.status(token: key.key).usedBytes == 1_000)
        try await store.shutdown()

        let reopened = try await RelayAccessService.open(directory: directory)
        #expect(try await reopened.status(token: key.key).remainingBytes == 0)
        try await reopened.shutdown()
    }

    @Test("Top-up is transactional and duplicate requests do not add twice")
    func topUp() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await RelayAccessService.open(directory: directory)
        let key = try await store.createAccount(name: "alice", monthlyBytes: 100)
        let principal = try await store.authenticate(key.key)
        _ = try await store.admit(principal, bytes: 80)
        let period = RelayBillingPeriod(now: Date()).id
        for _ in 0..<2 {
            let status = try await store.addQuota(account: "alice", month: period, bytes: 50, requestID: "one", reason: "support")
            #expect(status.remainingBytes == 70)
        }
        await #expect(throws: (any Error).self) {
            try await store.addQuota(account: "alice", month: period, bytes: 60, requestID: "one", reason: "support")
        }
        #expect(try await store.status(token: key.key).usedBytes == 80)
        try await store.shutdown()
    }

    @Test("Account settings and top-ups apply to separate monthly snapshots")
    func monthlySnapshots() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await RelayAccessService.open(directory: directory)
        let key = try await store.createAccount(name: "alice", monthlyBytes: 100)
        let first = try RelayBillingPeriod(month: "2026-11")
        let next = try RelayBillingPeriod(month: "2026-12")
        let principal = try await store.authenticate(key.key)
        _ = try await store.admit(principal, bytes: 90, now: first.start)
        _ = try await store.addQuota(account: key.accountID, month: first.id, bytes: 20, requestID: "nov", reason: "support", now: first.start)
        await #expect(throws: (any Error).self) {
            try await store.addQuota(account: key.accountID, month: next.id, bytes: 20, requestID: "future", reason: "support", now: first.start)
        }
        #expect(try await store.status(token: key.key, now: first.end.addingTimeInterval(-0.1)).remainingBytes == 30)
        #expect(try await store.status(token: key.key, now: next.start).remainingBytes == 100)
        _ = try await store.admit(principal, bytes: 100, now: next.start)
        await #expect(throws: RelayAccessFailure.self) { try await store.admit(principal, bytes: 1, now: next.start) }
        // A late retry for last month's adjustment must not refill this month.
        _ = try await store.addQuota(account: key.accountID, month: first.id, bytes: 20, requestID: "nov", reason: "support", now: next.start)
        #expect(try await store.status(token: key.key, now: next.start).remainingBytes == 0)
        #expect(first.end == next.start)
        #expect(first.start.timeIntervalSince1970 == 1_793_462_400)
        try await store.shutdown()
    }

    @Test("Oversized message preserves the remaining bytes; disabled and revoked credentials stop existing callers")
    func revocation() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await RelayAccessService.open(directory: directory)
        let key = try await store.createAccount(name: "alice", monthlyBytes: 100)
        let principal = try await store.authenticate(key.key)
        await #expect(throws: RelayAccessFailure.self) { try await store.admit(principal, bytes: 101) }
        #expect(try await store.status(token: key.key).remainingBytes == 100)
        try await store.setAccount(account: "alice", enabled: false)
        await #expect(throws: RelayAccessFailure.self) { try await store.admit(principal, bytes: 1) }
        #expect(try await store.status(token: key.key).enabled == false)
        try await store.setAccount(account: "alice", enabled: true)
        let replacement = try await store.rotateKey(account: "alice")
        await #expect(throws: RelayAccessFailure.self) { try await store.admit(principal, bytes: 1) }
        #expect(try await store.status(token: replacement.key).remainingBytes == 100)
        try await store.shutdown()
    }

    @Test("Corrupt storage fails closed and integer overflow does not mutate quota")
    func invalidStorageAndOverflow() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await RelayAccessService.open(directory: directory)
        let key = try await store.createAccount(name: "alice", monthlyBytes: Int64.max)
        await #expect(throws: (any Error).self) {
            try await store.addQuota(
                account: "alice",
                month: RelayBillingPeriod(now: Date()).id,
                bytes: 1,
                requestID: "overflow",
                reason: "invalid"
            )
        }
        #expect(try await store.status(token: key.key).totalBytes == Int64.max)
        try await store.shutdown()
        let corruptDirectory = directory.appendingPathComponent("corrupt")
        try FileManager.default.createDirectory(at: corruptDirectory, withIntermediateDirectories: true)
        try Data("not sqlite".utf8).write(to: corruptDirectory.appendingPathComponent("relay-access.sqlite"))
        await #expect(throws: (any Error).self) { try await RelayAccessService.open(directory: corruptDirectory) }
    }

    @Test("Usage ledger batches hot-path admits and flushes on 1 MiB, 500 ms, exhaustion, disconnect, and shutdown")
    func batchedUsageFlushes() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let relay = try await RelayAccessService.open(directory: directory)
        let admin = try await RelayAccessService.open(directory: directory)
        let key = try await relay.createAccount(name: "batched", monthlyBytes: 10 * 1_024 * 1_024)
        let principal = try await relay.authenticate(key.key)

        // 40 × 16 KiB = 640 KiB (< 1 MiB) stays buffered in memory without fsync storms.
        for _ in 0..<40 {
            _ = try await relay.admit(principal, bytes: 16_384)
        }
        #expect(await relay.ledgerFlushCount() == 0)

        // Crossing 1 MiB (30 more × 16 KiB = 1,120 KiB total) triggers one batched flush.
        for _ in 0..<30 {
            _ = try await relay.admit(principal, bytes: 16_384)
        }
        #expect(await relay.ledgerFlushCount() == 1)

        // Small tail flushes via the 500 ms timer.
        for _ in 0..<10 {
            _ = try await relay.admit(principal, bytes: 16_384)
        }
        #expect(await relay.ledgerFlushCount() == 1)
        try await Task.sleep(for: .milliseconds(650))
        #expect(await relay.ledgerFlushCount() == 2)

        // Explicit disconnect flush persists immediately.
        _ = try await relay.admit(principal, bytes: 16_384)
        #expect(await relay.ledgerFlushCount() == 2)
        await relay.flush(account: key.accountID)
        #expect(await relay.ledgerFlushCount() == 3)

        // Shutdown persists sub-threshold pending bytes before closing SQLite.
        _ = try await relay.admit(principal, bytes: 4_096)
        try await relay.shutdown()

        let expectedTotal = Int64(81 * 16_384 + 4_096)
        #expect(try await admin.status(token: key.key).usedBytes == expectedTotal)

        // Exhausting quota flushes synchronously, and out-of-process top-ups reconcile within TTL.
        let capped = try await RelayAccessService.open(directory: directory)
        let tightKey = try await capped.createAccount(name: "tight", monthlyBytes: 32_768)
        let tightPrincipal = try await capped.authenticate(tightKey.key)
        _ = try await capped.admit(tightPrincipal, bytes: 16_384)
        #expect(await capped.ledgerFlushCount() == 0)
        _ = try await capped.admit(tightPrincipal, bytes: 16_384)
        #expect(await capped.ledgerFlushCount() == 1)
        await #expect(throws: RelayAccessFailure.self) { try await capped.admit(tightPrincipal, bytes: 1) }

        let period = RelayBillingPeriod(now: Date()).id
        _ = try await admin.addQuota(account: "tight", month: period, bytes: 16_384, requestID: "topup-1", reason: "test")
        let afterTopUp = try await capped.admit(tightPrincipal, bytes: 8_192)
        #expect(afterTopUp.remainingBytes == 8_192)

        try await admin.shutdown()
        try await capped.shutdown()
    }

    @Test("Synchronous flush rollback drops rejected request bytes and blocks new traffic until write recovery (F1, F3)")
    func syncFlushRollbackAndWriteFailureGate() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let dbPath = directory.appendingPathComponent("relay-access.sqlite").path
        let relay = try await RelayAccessService.open(directory: directory)
        let admin = try await RelayAccessService.open(directory: directory)
        defer {
            Task {
                try? await relay.shutdown()
                try? await admin.shutdown()
            }
        }

        func setUsageUpdateBlocked(_ blocked: Bool) throws {
            let db = try RelaySQLite(path: dbPath)
            defer { try? db.close() }
            if blocked {
                try db.query("CREATE TRIGGER IF NOT EXISTS block_usage_update BEFORE UPDATE ON usage BEGIN SELECT RAISE(ABORT, 'injected write failure'); END")
            } else {
                try db.query("DROP TRIGGER IF EXISTS block_usage_update")
            }
        }

        // Case A: quota exhaustion boundary (900 admitted + 100 rejected on rollback).
        let exactKey = try await relay.createAccount(name: "exact-rollback", monthlyBytes: 1_000)
        let exactPrincipal = try await relay.authenticate(exactKey.key)
        _ = try await relay.admit(exactPrincipal, bytes: 900)
        try setUsageUpdateBlocked(true)

        await #expect(throws: (any Error).self) {
            _ = try await relay.admit(exactPrincipal, bytes: 100)
        }
        // F3: known write failure blocks both pace() and admit() with .unavailable, never .quotaExceeded.
        do {
            try await relay.pace(exactPrincipal, bytes: 50)
            Issue.record("pace() must reject while write failure is active")
        } catch {
            #expect(relayAccessFailure(error, using: relay).code == .unavailable)
        }
        do {
            _ = try await relay.admit(exactPrincipal, bytes: 50)
            Issue.record("admit() must reject while write failure is active")
        } catch {
            #expect(relayAccessFailure(error, using: relay).code == .unavailable)
        }

        try setUsageUpdateBlocked(false)
        // Only the previously succeeded 900 B are billed; retrying the rejected 100 B succeeds cleanly.
        #expect(try await relay.status(token: exactKey.key).usedBytes == 900)
        let retriedExact = try await relay.admit(exactPrincipal, bytes: 100)
        #expect(retriedExact.usedBytes == 1_000 && retriedExact.remainingBytes == 0)
        #expect(try await admin.status(token: exactKey.key).usedBytes == 1_000)

        // Case B: 1 MiB threshold boundary (983,040 admitted + 65,536 rejected on rollback).
        let batchKey = try await relay.createAccount(name: "batch-rollback", monthlyBytes: 2_000_000)
        let batchPrincipal = try await relay.authenticate(batchKey.key)
        _ = try await relay.admit(batchPrincipal, bytes: 983_040)
        try setUsageUpdateBlocked(true)
        await #expect(throws: (any Error).self) {
            _ = try await relay.admit(batchPrincipal, bytes: 65_536)
        }
        try setUsageUpdateBlocked(false)
        #expect(try await relay.status(token: batchKey.key).usedBytes == 983_040)
        let retriedBatch = try await relay.admit(batchPrincipal, bytes: 65_536)
        #expect(retriedBatch.usedBytes == 1_048_576)
        #expect(try await relay.status(token: batchKey.key).usedBytes == 1_048_576)
        #expect(try await admin.status(token: batchKey.key).usedBytes == 1_048_576)

        // Case C: direct retry after rollback without an intervening status() call also recovers cleanly.
        let directKey = try await relay.createAccount(name: "direct-retry", monthlyBytes: 2_000_000)
        let directPrincipal = try await relay.authenticate(directKey.key)
        _ = try await relay.admit(directPrincipal, bytes: 983_040)
        try setUsageUpdateBlocked(true)
        await #expect(throws: (any Error).self) {
            _ = try await relay.admit(directPrincipal, bytes: 65_536)
        }
        try setUsageUpdateBlocked(false)
        let recovered = try await relay.admit(directPrincipal, bytes: 65_536)
        #expect(recovered.usedBytes == 1_048_576)
        #expect(try await relay.status(token: directKey.key).usedBytes == 1_048_576)
        #expect(try await admin.status(token: directKey.key).usedBytes == 1_048_576)

        try await admin.shutdown()
        try await relay.shutdown()
    }

    @Test("Shutdown rejects cold and warm admissions and persists all committed bytes (F2)")
    func shutdownRejectsInFlightAndPostShutdownAdmissions() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let relay = try await RelayAccessService.open(directory: directory)
        let coldKey = try await relay.createAccount(name: "cold", monthlyBytes: 10_000)
        let warmKey = try await relay.createAccount(name: "warm", monthlyBytes: 10_000)
        let coldPrincipal = try await relay.authenticate(coldKey.key)
        let warmPrincipal = try await relay.authenticate(warmKey.key)

        // Warm account has 128 B committed before shutdown.
        _ = try await relay.admit(warmPrincipal, bytes: 128)

        // Block the single-thread DB queue for 200 ms, launch cold admit, then start shutdown 30 ms later.
        let blocker = Task {
            try await relay.perform { _ in
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        let coldAdmit = Task<Bool, Never> {
            do {
                _ = try await relay.admit(coldPrincipal, bytes: 512)
                return true
            } catch {
                return false
            }
        }
        try await Task.sleep(for: .milliseconds(30))
        let shutdownTask = Task { try await relay.shutdown() }
        try await blocker.value
        try await shutdownTask.value
        let coldSucceeded = await coldAdmit.value
        #expect(!coldSucceeded)

        // Warm-cached account must also fail pace() and admit() after shutdown.
        await #expect(throws: RelayAccessFailure.self) {
            try await relay.pace(warmPrincipal, bytes: 256)
        }
        await #expect(throws: RelayAccessFailure.self) {
            _ = try await relay.admit(warmPrincipal, bytes: 256)
        }

        let reopened = try await RelayAccessService.open(directory: directory)
        #expect(try await reopened.status(token: coldKey.key).usedBytes == (coldSucceeded ? 512 : 0))
        #expect(try await reopened.status(token: warmKey.key).usedBytes == 128)
        try await reopened.shutdown()
    }

    @Test("Disconnect flush failure automatically retries pending bytes while account stays idle (F6)")
    func disconnectFlushFailureAutoRetries() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let dbPath = directory.appendingPathComponent("relay-access.sqlite").path
        let relay = try await RelayAccessService.open(directory: directory)
        let key = try await relay.createAccount(name: "idle-retry", monthlyBytes: 100_000)
        let principal = try await relay.authenticate(key.key)

        _ = try await relay.admit(principal, bytes: 4_096)

        // Fail disconnect flush, then immediately restore SQLite writability.
        let triggerDB = try RelaySQLite(path: dbPath)
        try triggerDB.query("CREATE TRIGGER block_disconnect_flush BEFORE UPDATE ON usage BEGIN SELECT RAISE(ABORT, 'transient'); END")
        await relay.flush(account: key.accountID)
        try triggerDB.query("DROP TRIGGER block_disconnect_flush")
        try triggerDB.close()

        // Poll using an independent read-only SQLite connection without touching `relay`
        // so status() cannot mask missing automatic retry.
        let deadline = ContinuousClock.now + .seconds(2)
        var observed: Int64 = 0
        while ContinuousClock.now < deadline {
            let reader = try RelaySQLite(path: dbPath)
            let rows = try reader.query("SELECT used_bytes FROM usage WHERE account_id=?", [.text(key.accountID)])
            try reader.close()
            observed = rows.first?["used_bytes"].flatMap(Int64.init) ?? 0
            if observed == 4_096 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(observed == 4_096)
        try await relay.shutdown()
    }
}
