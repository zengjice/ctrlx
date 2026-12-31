import CtrlxNetworking

/// Coordinates `VersionCompatibility.appVersionOverride` across concurrent
/// test suites in the same process. Equal overrides share a reference count so
/// an earlier-finishing suite never restores `nil` mid-handshake for a sibling;
/// conflicting overrides wait for exclusive ownership.
@MainActor
package enum TestAppVersionOverride {
    private static var activeVersion: String?
    private static var activeCount = 0
    private static var savedOriginal: String?
    private static var waiters: [CheckedContinuation<Void, Never>] = []

    package static func withVersion<T>(
        _ version: String,
        operation: @MainActor () async throws -> T
    ) async rethrows -> T {
        while activeCount > 0, activeVersion != version {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
        if activeCount == 0 {
            savedOriginal = VersionCompatibility.appVersionOverride
            activeVersion = version
            VersionCompatibility.appVersionOverride = version
        }
        activeCount += 1
        defer {
            activeCount -= 1
            if activeCount == 0 {
                VersionCompatibility.appVersionOverride = savedOriginal
                savedOriginal = nil
                activeVersion = nil
                let pending = waiters
                waiters.removeAll()
                for waiter in pending {
                    waiter.resume()
                }
            }
        }
        return try await operation()
    }
}
