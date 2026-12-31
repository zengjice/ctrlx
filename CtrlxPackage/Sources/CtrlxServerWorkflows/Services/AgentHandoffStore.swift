import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Full verified snapshot of normalized conversation items stored privately on the Host
/// (never inside a user's project directory).
package struct AgentContextSnapshot: Codable, Equatable, Sendable, Identifiable {
    package let id: UUID
    package let createdAt: Date
    package let sourcePluginID: String
    package let sourceConversationID: String
    package let sourceWorkingDirectory: String
    package let parentSnapshotID: UUID?
    package let evidence: AgentHandoffFileEvidence
    package let omittedAtSource: Int
    package let items: [AgentHandoffItem]
    /// The native boundary before portable history was merged into these items.
    package var nativeFrontier: AgentHandoffItem? = nil
}

package enum AgentHandoffStage: String, Codable, Equatable, Sendable {
    case prepared
    case launchingTarget
    case targetReady
    case submitting
    case awaitingDelivery
    case accepted
    case uncertain
    case failed

    package var isActiveForRetention: Bool {
        switch self {
        case .prepared,
             .launchingTarget,
             .targetReady,
             .submitting,
             .awaitingDelivery,
             .uncertain:
            true
        case .accepted,
             .failed:
            false
        }
    }
}

/// Persistent journal entry for one cross-Agent handoff execution.
package struct AgentHandoffRecord: Codable, Equatable, Sendable, Identifiable {
    package let id: UUID
    package let requestID: UUID
    package let snapshotID: UUID
    package let parentHandoffID: UUID?
    package let source: AgentForkSource
    package let targetPluginID: String
    package let targetProviderID: String?
    package let requestedWorkingDirectory: String?
    package let targetWorkingDirectory: String
    package let worktree: ForkAgentSession.Worktree?
    package let windowName: String
    package let continuationPrompt: String
    package let pinnedItemIDs: [String]
    package var renderedPrompt: String
    package var renderedSHA256: String
    package var returnToHandoffID: UUID? = nil
    package var returningTo: AgentForkSource? = nil
    package var knownItemKeys: [String]? = nil
    package var targetMaximumInputBytes: Int? = nil
    package var contextBudget: AgentHandoffBudget? = nil
    package var targetPaneID: String?
    package var targetWorkspacePane: WorkspacePaneIdentity?
    package var targetAgentID: AgentID?
    package var targetProcessID: Int32?
    package var targetProcessRuntimeID: String?
    package var targetConversationID: String?
    package var targetDeliveryTurnID: String?
    package var messageID: UUID?
    package var stage: AgentHandoffStage
    package var errorMessage: String?
    package let createdAt: Date
    package var updatedAt: Date

    package var paneStatus: AgentHandoffPaneStatus? {
        guard targetPaneID != nil else { return nil }
        switch stage {
        case .launchingTarget,
             .targetReady,
             .submitting:
            return AgentHandoffPaneStatus(
                handoffID: id,
                sourcePluginID: source.pluginID,
                targetPluginID: targetPluginID,
                status: .delivering,
                message: errorMessage ?? "Delivering handoff context…",
                canRetry: false,
                updatedAt: updatedAt
            )
        case .awaitingDelivery:
            return AgentHandoffPaneStatus(
                handoffID: id,
                sourcePluginID: source.pluginID,
                targetPluginID: targetPluginID,
                status: .awaitingDelivery,
                message: errorMessage ?? "Finish startup in this tab, then retry handoff delivery.",
                canRetry: true,
                updatedAt: updatedAt
            )
        case .uncertain:
            return AgentHandoffPaneStatus(
                handoffID: id,
                sourcePluginID: source.pluginID,
                targetPluginID: targetPluginID,
                status: .uncertain,
                message: errorMessage ?? "Handoff delivery could not be confirmed. Check this terminal before sending again.",
                canRetry: false,
                updatedAt: updatedAt
            )
        case .failed:
            return AgentHandoffPaneStatus(
                handoffID: id,
                sourcePluginID: source.pluginID,
                targetPluginID: targetPluginID,
                status: .failed,
                message: errorMessage ?? "Handoff delivery failed.",
                canRetry: false,
                updatedAt: updatedAt
            )
        case .prepared,
             .accepted:
            return nil
        }
    }

    package var isEligibleForColdRead: Bool {
        guard targetPaneID != nil, targetProcessID != nil, targetProcessRuntimeID != nil else {
            return false
        }
        switch stage {
        case .targetReady,
             .submitting,
             .accepted,
             .uncertain:
            return true
        case .prepared,
             .launchingTarget,
             .awaitingDelivery,
             .failed:
            return false
        }
    }

    package func matchesRetry(
        request: ForkAgentSession,
        resolvedTargetPluginID: String,
        normalizedContinuation: String,
        normalizedPinnedIDs: [String]
    ) -> Bool {
        (source.matches(request.source) || request.source.matches(source))
            && targetPluginID == resolvedTargetPluginID
            && targetProviderID == request.targetProviderID
            && requestedWorkingDirectory == request.workingDirectory
            && worktree == request.worktree
            && continuationPrompt == normalizedContinuation
            && pinnedItemIDs == normalizedPinnedIDs
            && returnToHandoffID == request.returnToHandoffID
    }
}

package enum AgentHandoffReadError: Error, LocalizedError, Equatable, Sendable {
    case snapshotMissing
    case itemNotFound(String)

    package var errorDescription: String? {
        switch self {
        case .snapshotMissing:
            "The handoff snapshot is no longer available on this Host."
        case let .itemNotFound(itemID):
            "Handoff context item '\(itemID)' was not found."
        }
    }
}

/// Private Host-side persistence for cross-Agent context snapshots and handoff records.
/// Always writes under the Host's private state directory with `0o700` dirs / `0o600` files.
package actor AgentHandoffStore {
    package static let maxColdReadResponseBytes = 64 * 1_024
    package static let defaultColdReadLimit = 20
    package static let maxColdReadLimit = 50
    package static let defaultColdReadMaxChars = 8_000
    package static let minColdReadMaxChars = 256
    package static let maxColdReadMaxChars = 32_768
    package static let defaultSnapshotTTL: TimeInterval = 7 * 24 * 60 * 60

    package nonisolated let directory: URL
    private let snapshotsDirectory: URL
    private let recordsDirectory: URL
    private let now: @Sendable () -> Date
    private var loaded = false
    private var recordsByID: [UUID: AgentHandoffRecord] = [:]
    private var recordIDByRequestID: [UUID: UUID] = [:]
    private var observers: [UUID: AsyncStream<Void>.Continuation] = [:]

    package init(directory: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.snapshotsDirectory = directory.appendingPathComponent("snapshots", isDirectory: true)
        self.recordsDirectory = directory.appendingPathComponent("records", isDirectory: true)
        self.now = now
    }

    // MARK: - Snapshots

    package func saveSnapshot(_ snapshot: AgentContextSnapshot) throws {
        try ensureDirectories()
        let file = snapshotURL(for: snapshot.id)
        try writePrivateJSON(snapshot, to: file)
    }

    package func snapshot(id: UUID) throws -> AgentContextSnapshot? {
        let file = snapshotURL(for: id)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let decoded = try JSONDecoder().decode(AgentContextSnapshot.self, from: Data(contentsOf: file))
        guard decoded.id == id else {
            throw AgentForkError("The handoff snapshot has an invalid identity.")
        }
        return decoded
    }

    // MARK: - Records

    package func insertRecord(_ record: AgentHandoffRecord) throws {
        try loadRecordsIfNeeded()
        guard recordsByID[record.id] == nil else {
            throw AgentForkError("This handoff record already exists.")
        }
        guard recordIDByRequestID[record.requestID] == nil else {
            throw AgentForkError("This handoff request already exists.")
        }
        try persistRecord(record)
    }

    @discardableResult
    package func updateRecord(_ id: UUID, _ change: @Sendable (inout AgentHandoffRecord) throws -> Void) throws -> AgentHandoffRecord {
        try loadRecordsIfNeeded()
        guard var current = recordsByID[id] else {
            throw AgentForkError("The handoff record was not found.")
        }
        try change(&current)
        current.updatedAt = now()
        try persistRecord(current)
        return current
    }

    package func record(id: UUID) throws -> AgentHandoffRecord? {
        try loadRecordsIfNeeded()
        return recordsByID[id]
    }

    package func record(forRequestID requestID: UUID) throws -> AgentHandoffRecord? {
        try loadRecordsIfNeeded()
        guard let id = recordIDByRequestID[requestID] else { return nil }
        return recordsByID[id]
    }

    package func records() throws -> [AgentHandoffRecord] {
        try loadRecordsIfNeeded()
        return recordsByID.values.sorted { $0.createdAt < $1.createdAt }
    }

    package func submittingRecords() throws -> [AgentHandoffRecord] {
        try loadRecordsIfNeeded()
        return recordsByID.values.filter { $0.stage == .submitting }.sorted { $0.createdAt < $1.createdAt }
    }

    /// Returns records whose delivery may still receive or recover a native receipt
    /// (`.submitting` and `.uncertain` records carrying a `messageID`).
    package func reconcilableMessageRecords() throws -> [AgentHandoffRecord] {
        try loadRecordsIfNeeded()
        return recordsByID.values
            .filter { ($0.stage == .submitting || $0.stage == .uncertain) && $0.messageID != nil }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// Reconciles interrupted in-flight handoffs after a Host restart.
    /// Records that had entered terminal submission become `.uncertain` and are
    /// never resent automatically.
    @discardableResult
    package func reconcileOnStartup() throws -> [AgentHandoffRecord] {
        try loadRecordsIfNeeded()
        var changed: [AgentHandoffRecord] = []
        let timestamp = now()
        for id in recordsByID.keys {
            guard var record = recordsByID[id] else { continue }
            switch record.stage {
            case .submitting:
                record.stage = .uncertain
                record.errorMessage = "Handoff delivery was interrupted. Check the target Agent terminal; it was not resent automatically."
                record.updatedAt = timestamp
                try persistRecord(record)
                changed.append(record)
            case .launchingTarget,
                 .targetReady:
                if record.targetPaneID != nil {
                    record.stage = .awaitingDelivery
                    record.errorMessage = "Handoff startup was interrupted before delivery. Check the target tab and retry delivery when ready."
                } else {
                    record.stage = .failed
                    record.errorMessage = "Handoff stopped before creating the target tab."
                }
                record.updatedAt = timestamp
                try persistRecord(record)
                changed.append(record)
            case .prepared:
                record.stage = .failed
                record.errorMessage = "Handoff was interrupted before launching the target Agent."
                record.updatedAt = timestamp
                try persistRecord(record)
                changed.append(record)
            case .awaitingDelivery,
                 .accepted,
                 .uncertain,
                 .failed:
                break
            }
        }
        return changed
    }

    /// Deletes expired snapshot files while protecting snapshots referenced by
    /// active/non-expired records and their ancestor `parentSnapshotID` chains.
    @discardableResult
    package func pruneExpiredSnapshots(olderThan ttl: TimeInterval = defaultSnapshotTTL) throws -> Int {
        try loadRecordsIfNeeded()
        guard FileManager.default.fileExists(atPath: snapshotsDirectory.path) else { return 0 }
        let cutoff = now().addingTimeInterval(-ttl)

        var protected = Set<UUID>()
        var frontier: [UUID] = []
        for record in recordsByID.values where record.stage.isActiveForRetention || record.updatedAt >= cutoff {
            if protected.insert(record.snapshotID).inserted {
                frontier.append(record.snapshotID)
            }
        }
        while let currentID = frontier.popLast() {
            if let snap = try? snapshot(id: currentID), let parentID = snap.parentSnapshotID, protected.insert(parentID).inserted {
                frontier.append(parentID)
            }
        }

        var deleted = 0
        let files = try FileManager.default.contentsOfDirectory(at: snapshotsDirectory, includingPropertiesForKeys: [.contentModificationDateKey])
        for file in files where file.pathExtension == "json" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
            guard !protected.contains(id) else { continue }
            let createdAt: Date?
            if let snap = try? snapshot(id: id) {
                createdAt = snap.createdAt
            } else {
                createdAt = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
            if let createdAt, createdAt < cutoff {
                try FileManager.default.removeItem(at: file)
                deleted += 1
            }
        }
        return deleted
    }

    /// Returns verified parent-chain evidence when the source conversation was
    /// itself created by an earlier accepted CtrlX handoff.
    package func verifiedParent(
        forPluginID pluginID: String,
        conversationID: String
    ) throws -> (parentHandoffID: UUID, parentSnapshotID: UUID, verified: AgentHandoffVerifiedParent)? {
        try loadRecordsIfNeeded()
        guard !conversationID.isEmpty else { return nil }
        let candidate = recordsByID.values
            .filter {
                $0.stage == .accepted
                    && $0.targetPluginID == pluginID
                    && $0.targetConversationID == conversationID
            }
            .max(by: { $0.updatedAt < $1.updatedAt })
        guard let record = candidate, let snap = try snapshot(id: record.snapshotID) else {
            return nil
        }
        // Claude's hook turn ID does not match the JSONL entry UUID, whereas Codex and
        // Antigravity emit matching native turn IDs in both hooks and transcripts.
        let expectedTurnID: String? = (pluginID == "claude-code") ? nil : record.targetDeliveryTurnID
        let verified = AgentHandoffVerifiedParent(
            handoffID: record.id,
            parentItems: snap.items,
            expectedPromptSHA256: record.renderedSHA256,
            expectedNativeTurnID: expectedTurnID,
            priorContinuationPrompt: record.continuationPrompt
        )
        return (record.id, snap.id, verified)
    }

    package func ancestors(pluginID: String, conversationID: String) throws -> [AgentHandoffRecord] {
        guard let parent = try verifiedParent(forPluginID: pluginID, conversationID: conversationID) else { return [] }
        var next: UUID? = parent.parentHandoffID
        var visited: Set<UUID> = []
        var conversations: Set<String> = []
        var result: [AgentHandoffRecord] = []
        while
            let id = next, visited.insert(id).inserted, result.count < 16,
            let record = recordsByID[id], record.stage == .accepted {
            let key = record.source.pluginID + ":" + record.source.sessionID
            if
                conversations.insert(key).inserted,
                record.source.pluginID != pluginID || record.source.sessionID != conversationID {
                result.append(record)
            }
            next = record.parentHandoffID
        }
        return result
    }

    package func panePresentations() throws -> [WorkspacePaneIdentity: AgentHandoffPaneStatus] {
        try loadRecordsIfNeeded()
        var latestByPane: [UUID: (identity: WorkspacePaneIdentity, status: AgentHandoffPaneStatus)] = [:]
        for record in recordsByID.values {
            guard let identity = record.targetWorkspacePane, let status = record.paneStatus else { continue }
            if let existing = latestByPane[identity.paneID], existing.status.updatedAt > status.updatedAt {
                continue
            }
            latestByPane[identity.paneID] = (identity, status)
        }
        return Dictionary(uniqueKeysWithValues: latestByPane.values.map { ($0.identity, $0.status) })
    }

    // MARK: - Cold-Read Query (Bounded to 64 KiB)

    package func readContext(
        handoffID: UUID,
        itemID: String?,
        afterSequence: Int?,
        offset: Int?,
        limit: Int?,
        maxChars: Int?
    ) throws -> [String: JSONValue] {
        try loadRecordsIfNeeded()
        guard let record = recordsByID[handoffID], let snap = try snapshot(id: record.snapshotID) else {
            throw AgentHandoffReadError.snapshotMissing
        }
        let clampedMaxChars = max(Self.minColdReadMaxChars, min(maxChars ?? Self.defaultColdReadMaxChars, Self.maxColdReadMaxChars))
        if let itemID {
            return try readSingleItem(
                handoffID: handoffID,
                snapshot: snap,
                itemID: itemID,
                offset: max(0, offset ?? 0),
                maxChars: clampedMaxChars
            )
        }
        let clampedLimit = max(1, min(limit ?? Self.defaultColdReadLimit, Self.maxColdReadLimit))
        return readItemPage(
            handoffID: handoffID,
            snapshot: snap,
            afterSequence: afterSequence,
            offset: max(0, offset ?? 0),
            limit: clampedLimit,
            maxChars: clampedMaxChars
        )
    }

    private func readSingleItem(
        handoffID: UUID,
        snapshot: AgentContextSnapshot,
        itemID: String,
        offset: Int,
        maxChars: Int
    ) throws -> [String: JSONValue] {
        guard let item = snapshot.items.first(where: { $0.id == itemID }) else {
            throw AgentHandoffReadError.itemNotFound(itemID)
        }
        let totalLength = item.text.count
        let clampedOffset = min(offset, totalLength)
        var sliceLength = min(maxChars, max(0, totalLength - clampedOffset))

        func makePayload(length: Int) -> [String: JSONValue] {
            let start = item.text.index(item.text.startIndex, offsetBy: clampedOffset)
            let end = item.text.index(start, offsetBy: length)
            let textSlice = String(item.text[start..<end])
            let endOffset = clampedOffset + length
            let hasMore = endOffset < totalLength
            var itemObject = itemMetadataJSON(item)
            itemObject["text"] = .string(textSlice)
            itemObject["totalLength"] = .int(totalLength)
            itemObject["offset"] = .int(clampedOffset)
            itemObject["hasMore"] = .bool(hasMore)
            if hasMore {
                itemObject["nextOffset"] = .int(endOffset)
            }
            return [
                "handoffId": .string(handoffID.uuidString.lowercased()),
                "snapshotId": .string(snapshot.id.uuidString.lowercased()),
                "sourcePluginId": .string(snapshot.sourcePluginID),
                "item": .object(itemObject),
            ]
        }

        var payload = makePayload(length: sliceLength)
        while sliceLength > 0, encodedResponseByteCount(payload) > Self.maxColdReadResponseBytes {
            sliceLength = sliceLength / 2
            payload = makePayload(length: sliceLength)
        }
        return payload
    }

    private func readItemPage(
        handoffID: UUID,
        snapshot: AgentContextSnapshot,
        afterSequence: Int?,
        offset: Int,
        limit: Int,
        maxChars: Int
    ) -> [String: JSONValue] {
        let candidates: [AgentHandoffItem]
        if let afterSequence {
            candidates = snapshot.items.filter { $0.sequence > afterSequence }
        } else {
            candidates = Array(snapshot.items.dropFirst(offset))
        }

        let maxSequence = snapshot.items.last?.sequence ?? 0
        var selectedJSON: [JSONValue] = []
        var remainingChars = maxChars
        var lastSequence: Int?

        func buildEnvelope(items: [JSONValue], nextSequence: Int?, hasMore: Bool) -> [String: JSONValue] {
            var result: [String: JSONValue] = [
                "handoffId": .string(handoffID.uuidString.lowercased()),
                "snapshotId": .string(snapshot.id.uuidString.lowercased()),
                "sourcePluginId": .string(snapshot.sourcePluginID),
                "totalItems": .int(snapshot.items.count),
                "items": .array(items),
                "hasMore": .bool(hasMore),
            ]
            if let nextSequence {
                result["nextSequence"] = .int(nextSequence)
            }
            return result
        }

        for item in candidates.prefix(limit) {
            if !selectedJSON.isEmpty, remainingChars <= 0 {
                break
            }
            var textLength = min(item.text.count, max(1, remainingChars))
            var truncated = textLength < item.text.count

            func makeEntry(length: Int, isTruncated: Bool) -> JSONValue {
                var obj = itemMetadataJSON(item)
                let slice = String(item.text.prefix(length))
                obj["text"] = .string(slice)
                obj["fullLength"] = .int(item.text.count)
                obj["truncated"] = .bool(isTruncated)
                return .object(obj)
            }

            var candidateEntry = makeEntry(length: textLength, isTruncated: truncated)
            var trialItems = selectedJSON + [candidateEntry]
            let trialHasMore = item.sequence < maxSequence
            var envelope = buildEnvelope(items: trialItems, nextSequence: item.sequence, hasMore: trialHasMore)

            if encodedResponseByteCount(envelope) > Self.maxColdReadResponseBytes {
                if !selectedJSON.isEmpty {
                    break
                }
                while textLength > 0, encodedResponseByteCount(envelope) > Self.maxColdReadResponseBytes {
                    textLength = textLength / 2
                    truncated = textLength < item.text.count
                    candidateEntry = makeEntry(length: textLength, isTruncated: truncated)
                    trialItems = [candidateEntry]
                    envelope = buildEnvelope(items: trialItems, nextSequence: item.sequence, hasMore: trialHasMore)
                }
            }

            selectedJSON.append(candidateEntry)
            lastSequence = item.sequence
            remainingChars -= textLength
        }

        let hasMore: Bool
        if let lastSequence {
            hasMore = lastSequence < maxSequence
        } else {
            hasMore = false
        }
        return buildEnvelope(items: selectedJSON, nextSequence: hasMore ? lastSequence : nil, hasMore: hasMore)
    }

    private func itemMetadataJSON(_ item: AgentHandoffItem) -> [String: JSONValue] {
        var obj: [String: JSONValue] = [
            "id": .string(item.id),
            "sequence": .int(item.sequence),
            "kind": .string(item.kind.rawValue),
            "role": .string(item.role.rawValue),
        ]
        if let timestamp = item.timestamp {
            obj["timestamp"] = .string(ISO8601DateFormatter().string(from: timestamp))
        }
        if let pluginID = item.sourcePluginID {
            obj["sourcePluginId"] = .string(pluginID)
        }
        if let turnID = item.nativeTurnID {
            obj["nativeTurnId"] = .string(turnID)
        }
        if let exitCode = item.exitCode {
            obj["exitCode"] = .int(exitCode)
        }
        if let filePaths = item.filePaths, !filePaths.isEmpty {
            obj["filePaths"] = .array(filePaths.map { .string($0) })
        }
        if let status = item.status {
            obj["status"] = .string(status)
        }
        return obj
    }

    private func encodedResponseByteCount(_ result: [String: JSONValue]) -> Int {
        let envelope = JSONRPCResponse(id: "00000000-0000-0000-0000-000000000000", result: result)
        return (try? JSONEncoder().encode(envelope).count) ?? (Self.maxColdReadResponseBytes + 1)
    }

    // MARK: - Observation

    package func changes() -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            observers[id] = continuation
            continuation.yield(())
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeObserver(id) }
            }
        }
    }

    private func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    private func notifyObservers() {
        for observer in observers.values {
            observer.yield(())
        }
    }

    // MARK: - Disk I/O

    private func ensureDirectories() throws {
        let fm = FileManager.default
        let perms: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: perms)
        try fm.createDirectory(at: snapshotsDirectory, withIntermediateDirectories: true, attributes: perms)
        try fm.createDirectory(at: recordsDirectory, withIntermediateDirectories: true, attributes: perms)
        try fm.setAttributes(perms, ofItemAtPath: directory.path)
        try fm.setAttributes(perms, ofItemAtPath: snapshotsDirectory.path)
        try fm.setAttributes(perms, ofItemAtPath: recordsDirectory.path)
    }

    private func writePrivateJSON<T: Encodable>(_ value: T, to file: URL) throws {
        let data = try JSONEncoder().encode(value)
        let tempURL = file.deletingLastPathComponent()
            .appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closed = false
        var renamed = false
        defer {
            if !closed {
                _ = close(fd)
            }
            if !renamed {
                _ = unlink(tempURL.path)
            }
        }
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var writtenTotal = 0
            while writtenTotal < buffer.count {
                #if canImport(Darwin)
                    let written = Darwin.write(fd, base.advanced(by: writtenTotal), buffer.count - writtenTotal)
                #elseif canImport(Glibc)
                    let written = Glibc.write(fd, base.advanced(by: writtenTotal), buffer.count - writtenTotal)
                #endif
                if written < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard written > 0 else {
                    throw POSIXError(.EIO)
                }
                writtenTotal += written
            }
        }
        guard fsync(fd) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        closed = true
        guard close(fd) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard rename(tempURL.path, file.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        renamed = true
    }

    private func persistRecord(_ record: AgentHandoffRecord) throws {
        try ensureDirectories()
        try writePrivateJSON(record, to: recordURL(for: record.id))
        recordsByID[record.id] = record
        recordIDByRequestID[record.requestID] = record.id
        notifyObservers()
    }

    private func loadRecordsIfNeeded() throws {
        guard !loaded else { return }
        guard FileManager.default.fileExists(atPath: recordsDirectory.path) else {
            loaded = true
            return
        }
        let files = try FileManager.default.contentsOfDirectory(at: recordsDirectory, includingPropertiesForKeys: nil)
        let decoder = JSONDecoder()
        var loadedRecords: [UUID: AgentHandoffRecord] = [:]
        var loadedByRequest: [UUID: UUID] = [:]
        for file in files where file.pathExtension == "json" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
            let record = try decoder.decode(AgentHandoffRecord.self, from: Data(contentsOf: file))
            guard record.id == id else { continue }
            loadedRecords[record.id] = record
            loadedByRequest[record.requestID] = record.id
        }
        recordsByID = loadedRecords
        recordIDByRequestID = loadedByRequest
        loaded = true
    }

    private func snapshotURL(for id: UUID) -> URL {
        snapshotsDirectory.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }

    private func recordURL(for id: UUID) -> URL {
        recordsDirectory.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }
}
