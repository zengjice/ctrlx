import CtrlxVaultProtocol
import Darwin
import Foundation

/// Persists non-secret metadata (`plugin_id`, `provider_id`, `allowed_base_url`,
/// `auth_header`, `updated_at`) in `~/.ctrlx/vault/providers.json` (`0600`) so
/// the GUI and `ctrlx vault ls` can inspect Vault bindings without unlocking
/// Data Protection Keychain. Never stores API keys.
public struct VaultMetadataStore: Sendable {
    public struct StoreDocument: Codable, Sendable, Equatable {
        public var version: Int
        public var providers: [VaultProviderMetadata]

        public init(version: Int = 1, providers: [VaultProviderMetadata] = []) {
            self.version = version
            self.providers = providers
        }
    }

    public let fileURL: URL

    public init(ctrlxRootDirectory: URL? = nil) {
        let root = (ctrlxRootDirectory ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ctrlx", isDirectory: true))
            .standardizedFileURL
        self.fileURL = root.appendingPathComponent("vault/providers.json")
    }

    public func list() throws -> [VaultProviderMetadata] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(StoreDocument.self, from: data).providers
    }

    public func metadata(pluginID: String, providerID: String) -> VaultProviderMetadata? {
        (try? list())?.first(where: { $0.pluginID == pluginID && $0.providerID == providerID })
    }

    /// Throwing variant of `metadata(pluginID:providerID:)` so migration and
    /// helper verification can distinguish a confirmed absent entry (`nil`)
    /// from an unreadable or corrupt `providers.json` index (`R23`).
    public func metadataThrowing(pluginID: String, providerID: String) throws -> VaultProviderMetadata? {
        try list().first(where: { $0.pluginID == pluginID && $0.providerID == providerID })
    }

    public func upsert(_ entry: VaultProviderMetadata) throws {
        try withFileLock {
            var entries = try list()
            if let idx = entries.firstIndex(where: { $0.pluginID == entry.pluginID && $0.providerID == entry.providerID }) {
                entries[idx] = entry
            } else {
                entries.append(entry)
            }
            entries.sort { ($0.pluginID, $0.providerID) < ($1.pluginID, $1.providerID) }
            try writeUnlocked(entries)
        }
    }

    public func remove(pluginID: String, providerID: String) throws {
        try withFileLock {
            var entries = try list()
            entries.removeAll { $0.pluginID == pluginID && $0.providerID == providerID }
            try writeUnlocked(entries)
        }
    }

    /// Atomically validates and stages the metadata index update BEFORE mutating
    /// Keychain so corrupt `providers.json` or an unwritable vault directory
    /// fails cleanly without overwriting an existing Vault secret. Always mints
    /// a fresh unique `revision` token for this write.
    ///
    /// When `ifAbsent` is `true` (used by `ctrlx vault migrate`), verifies
    /// under `providers.lock` BEFORE touching Keychain that no entry exists yet
    /// for `(pluginID, providerID)`; throws `VaultError.entryAlreadyExists` if
    /// an independent `vault set` committed first (`R36`).
    @discardableResult
    public func storeSecretAtomically(
        record: VaultProviderSecretRecord,
        reason: String,
        keychain: VaultKeychainClient,
        updatedAt: Date = Date(),
        revision: String = UUID().uuidString,
        ifAbsent: Bool = false,
        beforeCommit: (@Sendable () throws -> Void)? = nil
    ) async throws -> VaultProviderMetadata {
        let metadata = VaultProviderMetadata(
            pluginID: record.pluginID,
            providerID: record.providerID,
            allowedBaseUrl: record.allowedBaseUrl,
            authHeader: record.authHeader,
            updatedAt: updatedAt,
            revision: revision
        )
        try await commitWithKeychain(
            operationLabel: "store \(record.pluginID)/\(record.providerID)",
            mutateMetadata: { entries in
                var updated = entries
                if let idx = updated.firstIndex(where: { $0.pluginID == metadata.pluginID && $0.providerID == metadata.providerID }) {
                    if ifAbsent {
                        throw VaultError.entryAlreadyExists(
                            "Refusing conditional Vault create for \(metadata.pluginID)/\(metadata.providerID): an entry already exists."
                        )
                    }
                    updated[idx] = metadata
                } else {
                    updated.append(metadata)
                }
                updated.sort { ($0.pluginID, $0.providerID) < ($1.pluginID, $1.providerID) }
                return updated
            },
            mutateKeychain: {
                try await keychain.store(record, reason)
            },
            beforeCommit: beforeCommit
        )
        return metadata
    }

    /// Atomically validates and stages the metadata index removal BEFORE deleting
    /// from Keychain so corrupt `providers.json` or an unwritable vault directory
    /// fails cleanly without deleting an existing Vault secret.
    ///
    /// When `expectedRevision` is provided, verifies under `providers.lock`
    /// BEFORE touching Keychain that the stored entry's `revision` still matches
    /// (atomic compare-and-delete); throws `VaultError.revisionMismatch` without
    /// modifying Keychain or metadata if another write superseded it.
    public func removeSecretAtomically(
        pluginID: String,
        providerID: String,
        reason: String,
        keychain: VaultKeychainClient,
        expectedRevision: String? = nil,
        beforeCommit: (@Sendable () throws -> Void)? = nil
    ) async throws {
        try await commitWithKeychain(
            operationLabel: "remove \(pluginID)/\(providerID)",
            mutateMetadata: { entries in
                if let expectedRevision {
                    guard
                        let existing = entries.first(where: { $0.pluginID == pluginID && $0.providerID == providerID }),
                        existing.revision == expectedRevision else {
                        throw VaultError.revisionMismatch(
                            "Refusing conditional Vault delete for \(pluginID)/\(providerID): stored revision no longer matches '\(expectedRevision)'."
                        )
                    }
                }
                return entries.filter { !($0.pluginID == pluginID && $0.providerID == providerID) }
            },
            mutateKeychain: {
                try await keychain.delete(pluginID, providerID, reason)
            },
            beforeCommit: beforeCommit
        )
    }

    private func commitWithKeychain(
        operationLabel: String,
        mutateMetadata: ([VaultProviderMetadata]) throws -> [VaultProviderMetadata],
        mutateKeychain: () async throws -> Void,
        beforeCommit: (@Sendable () throws -> Void)?
    ) async throws {
        let fd = try acquireFileLock()
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }

        // Pre-validate index decodability and stage the new index bytes in the
        // same directory BEFORE touching Keychain or prompting Touch ID.
        let currentEntries = try list()
        let nextEntries = try mutateMetadata(currentEntries)
        let stagedURL = try stageWriteUnlocked(nextEntries)
        var committed = false
        defer {
            if !committed {
                _ = unlink(stagedURL.path)
            }
        }

        try await mutateKeychain()

        do {
            try beforeCommit?()
            guard Darwin.rename(stagedURL.path, fileURL.path) == 0 else {
                throw VaultError.processFailure(String(cString: strerror(errno)))
            }
            committed = true
        } catch {
            throw VaultError.partialCommit(
                "Keychain was already modified to \(operationLabel), but committing \(fileURL.path) failed: \(error.localizedDescription). Repair the Vault metadata file and retry."
            )
        }
    }

    private func acquireFileLock() throws -> Int32 {
        let fm = FileManager.default
        let parent = fileURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockURL = parent.appendingPathComponent("providers.lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            throw VaultError.processFailure("Failed to open Vault metadata lock: \(String(cString: strerror(errno)))")
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            let code = errno
            close(fd)
            throw VaultError.processFailure("Failed to lock Vault metadata store: \(String(cString: strerror(code)))")
        }
        return fd
    }

    private func withFileLock<T>(_ body: () throws -> T) throws -> T {
        let fd = try acquireFileLock()
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        return try body()
    }

    private func stageWriteUnlocked(_ entries: [VaultProviderMetadata]) throws -> URL {
        let parent = fileURL.deletingLastPathComponent()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(StoreDocument(providers: entries))
        let tempURL = parent.appendingPathComponent("providers.json.tmp.\(UUID().uuidString)")
        let fd = open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else {
            throw VaultError.processFailure("Failed to stage Vault metadata file: \(String(cString: strerror(errno)))")
        }
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                while written < rawBuffer.count {
                    let n = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw VaultError.processFailure("Failed to write staged Vault metadata: \(String(cString: strerror(errno)))")
                    }
                    written += n
                }
            }
            if fsync(fd) != 0 {
                throw VaultError.processFailure("Failed to sync staged Vault metadata: \(String(cString: strerror(errno)))")
            }
            _ = fchmod(fd, 0o600)
            close(fd)
            return tempURL
        } catch {
            close(fd)
            _ = unlink(tempURL.path)
            throw error
        }
    }

    private func writeUnlocked(_ entries: [VaultProviderMetadata]) throws {
        let stagedURL = try stageWriteUnlocked(entries)
        guard Darwin.rename(stagedURL.path, fileURL.path) == 0 else {
            let code = errno
            _ = unlink(stagedURL.path)
            throw VaultError.processFailure("Failed to commit Vault metadata: \(String(cString: strerror(code)))")
        }
    }
}
