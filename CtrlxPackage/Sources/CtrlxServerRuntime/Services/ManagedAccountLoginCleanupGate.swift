#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import Darwin
    import Foundation

    /// Tracks in-flight login cancellation/cleanup tasks in a per-plugin FIFO
    /// chain and records any failed temporary directory cleanup so neither an
    /// immediate retry after Cancel nor repeated close/reopen sequences can
    /// deadlock or allocate a second directory before prior attempts exit and
    /// clean up.
    @MainActor
    final package class ManagedAccountLoginCleanupGate {
        private var blockedPathsByPlugin: [String: String] = [:]
        private var tailTaskByPlugin: [String: (id: UUID, task: Task<Void, Never>)] = [:]

        package init() { }

        package nonisolated static func cleanupFailedLoginDirectory(
            at path: String,
            removeItem: (String) throws -> Void = { try FileManager.default.removeItem(atPath: $0) }
        ) -> String? {
            do {
                try removeItem(path)
                return nil
            } catch {
                let nsError = error as NSError
                if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError {
                    return nil
                }
                if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
                    return nil
                }
                return error.localizedDescription
            }
        }

        package func blockedPath(for pluginID: String) -> String? {
            blockedPathsByPlugin[pluginID]
        }

        package func hasInFlightAttempt(for pluginID: String) -> Bool {
            tailTaskByPlugin[pluginID] != nil
        }

        @discardableResult
        package func enqueueAttempt(
            id: UUID = UUID(),
            for pluginID: String,
            operation: @escaping @MainActor (_ predecessor: Task<Void, Never>?) async -> Void
        ) -> Task<Void, Never> {
            let predecessor = tailTaskByPlugin[pluginID]?.task
            let task = Task { @MainActor in
                defer {
                    if self.tailTaskByPlugin[pluginID]?.id == id {
                        self.tailTaskByPlugin.removeValue(forKey: pluginID)
                    }
                }
                await operation(predecessor)
            }
            tailTaskByPlugin[pluginID] = (id: id, task: task)
            return task
        }

        @discardableResult
        package func cleanupFailedDirectory(
            at path: String,
            for pluginID: String,
            removeItem: (String) throws -> Void = { try FileManager.default.removeItem(atPath: $0) }
        ) -> String? {
            if let error = Self.cleanupFailedLoginDirectory(at: path, removeItem: removeItem) {
                blockedPathsByPlugin[pluginID] = path
                return error
            }
            if blockedPathsByPlugin[pluginID] == path {
                blockedPathsByPlugin.removeValue(forKey: pluginID)
            }
            return nil
        }

        package func ensureReadyForNewAttempt(
            for pluginID: String,
            after predecessor: Task<Void, Never>?,
            removeItem: (String) throws -> Void = { try FileManager.default.removeItem(atPath: $0) }
        ) async -> (path: String, error: String)? {
            await predecessor?.value
            guard let blockedPath = blockedPathsByPlugin[pluginID] else { return nil }
            if let error = Self.cleanupFailedLoginDirectory(at: blockedPath, removeItem: removeItem) {
                return (blockedPath, error)
            }
            blockedPathsByPlugin.removeValue(forKey: pluginID)
            return nil
        }
    }
#endif
