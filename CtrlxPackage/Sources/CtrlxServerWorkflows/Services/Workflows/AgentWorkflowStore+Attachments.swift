import CtrlxServerCore
import CtrlxCore
import CtrlxNetworking
import Darwin
import Foundation
import os

extension AgentWorkflowStore {
    package struct PendingAttachment {
        package let name: String
        package let mediaType: String
        package let size: Int
        package var activity = ContinuousClock.now
    }

    private static let attachmentLogger = Logger(subsystem: "com.jicezeng.ctrlx", category: "WorkflowAttachments")

    private var attachmentsDirectory: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("attachments", isDirectory: true)
    }

    private func attachmentDirectory(_ id: UUID) -> URL {
        attachmentsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// Run once before exposing the service. Unregistered UUID directories are
    /// partial transfers from a previous Host process; committed imports remain.
    package func recoverAttachmentStorage() throws {
        guard pendingAttachments.isEmpty, busyAttachmentUploads.isEmpty else {
            throw AgentWorkflowError("Cannot recover attachment storage during an upload.")
        }
        let known = try Set((load().attachments ?? []).map(\.id))
        guard FileManager.default.fileExists(atPath: attachmentsDirectory.path) else { return }
        for directory in try FileManager.default.contentsOfDirectory(at: attachmentsDirectory, includingPropertiesForKeys: nil) {
            guard let id = UUID(uuidString: directory.lastPathComponent), !known.contains(id) else { continue }
            try FileManager.default.removeItem(at: directory)
        }
    }

    package func attachmentMetadata(_ ids: [UUID]) throws -> [AgentWorkflowAttachment] {
        let archive = try load()
        guard ids.count <= AgentWorkflowWire.maximumAttachments else {
            throw AgentWorkflowError("Read up to 32 attachments at a time.")
        }
        return try ids.map { id in
            guard let item = archive.attachments?.first(where: { $0.id == id }) else {
                throw AgentWorkflowError("A workflow attachment is missing. Import it again before continuing.")
            }
            return item
        }
    }

    /// Operator-only reads use the stored UUID, never a caller-supplied Host path.
    package func attachmentChunk(id: UUID, offset: Int) throws -> AgentWorkflowAttachmentChunk {
        let file = try attachmentFiles([id], instance: nil)[0]
        guard
            ["image/png", "image/jpeg"].contains(file.attachment.mediaType),
            file.attachment.byteCount > 0, file.attachment.byteCount <= 20 * 1_024 * 1_024,
            offset >= 0, offset < file.attachment.byteCount else {
            throw AgentWorkflowError("Choose a supported workflow image and a valid read offset.")
        }
        let fd = Darwin.open(file.url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw AgentWorkflowError("Cannot open the workflow image.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == file.attachment.byteCount else {
            throw AgentWorkflowError("The workflow image changed after import.")
        }
        try handle.seek(toOffset: UInt64(offset))
        let count = min(AgentWorkflowWire.attachmentChunkBytes, Int(file.attachment.byteCount) - offset)
        guard let data = try handle.read(upToCount: count), data.count == count else {
            throw AgentWorkflowError("The workflow image is incomplete.")
        }
        return .init(id: id, offset: offset, data: data)
    }

    package func validateAttachments(_ ids: Set<UUID>, in archive: AgentWorkflowArchive) throws {
        let available = Set((archive.attachments ?? []).map(\.id))
        guard ids.count <= AgentWorkflowWire.maximumAttachments, ids.isSubset(of: available) else {
            throw AgentWorkflowError("A workflow supports up to 32 imported attachments. Import missing files again before saving or starting.")
        }
    }

    package func invocationAttachments(
        _ invocation: AgentWorkflowInvocation, instance: AgentWorkflowInstance,
        status: AgentWorkflowInvocationStatus, now: Date
    ) throws -> [AgentWorkflowAttachmentFile] {
        let archive = try load()
        guard
            let run = archive.runs.first(where: { $0.id == invocation.delivery.runID }),
            !run.status.isTerminal,
            run.status == .running || status == .running,
            run.authorizationExpiresAt > now,
            let saved = run.invocations.first(where: { $0.id == invocation.id }),
            saved.status == status, saved.round == run.round, saved.delivery == invocation.delivery,
            let bound = run.instance(for: saved),
            bound.matchesBinding(instance) || (invocation.nativeTurnID != nil && bound.matchesConversation(instance)) else {
            throw AgentWorkflowError("This invocation is no longer authorized to read workflow attachments.")
        }
        return try attachmentFiles(saved.delivery.input.attachmentIDs, instance: instance)
    }

    package func definitionAttachments(
        id: UUID,
        revision: Int,
        initialInput: AgentWorkflowInput? = nil,
        additionalAttachmentIDs: [UUID]? = nil,
        presetOptions: AgentWorkflowPresetOptions? = nil,
        startRoomID: UUID? = nil
    ) throws -> [AgentWorkflowAttachmentFile] {
        let archive = try load()
        var (definition, _, _) = try archive.resolvedStartDefinition(
            id: id,
            expectedRevision: revision,
            presetOptions: presetOptions,
            startRoomID: startRoomID
        )
        let normalizedAdditional = Self.normalizedAttachmentIDs(additionalAttachmentIDs)
        if let initialInput {
            guard normalizedAdditional == nil else {
                throw AgentWorkflowError("Pass either an explicit initial input or additional attachments, not both.")
            }
            definition.initialInput = initialInput
        } else if let normalizedAdditional {
            Self.applyingAdditionalAttachments(normalizedAdditional, to: &definition)
        }
        try AgentWorkflowWire.validate(definition)
        try validateAttachments(definition.attachmentIDs, in: archive)
        var files: [AgentWorkflowAttachmentFile] = []
        for node in definition.nodes {
            let ids = node.input.attachmentIDs + (definition.initialTask(for: node) == .textAndAttachments ? definition.initialInput.attachmentIDs : [])
            files += try attachmentFiles(Array(Set(ids)), instance: nil)
        }
        var seen: Set<UUID> = []
        return files.filter { seen.insert($0.attachment.id).inserted }
    }

    package func validateStartAttachments(
        _ definition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance],
        autoCreateCapabilities: [UUID: AgentWorkflowCapabilities] = [:]
    ) throws {
        for node in definition.nodes {
            let ids = node.input.attachmentIDs + (definition.initialTask(for: node) == .textAndAttachments ? definition.initialInput.attachmentIDs : [])
            guard !ids.isEmpty else { continue }
            if let instance = definition.instance(for: node.agentInstanceID, in: instances) {
                _ = try attachmentFiles(Array(Set(ids)), instance: instance)
            } else if let roleID = node.agentInstanceID, let capabilities = autoCreateCapabilities[roleID] {
                let roleName = definition.agents.first { $0.id == roleID }?.name ?? "Auto-created Agent"
                for attachment in try attachmentMetadata(Array(Set(ids))) {
                    guard Self.fileExtension(for: attachment.mediaType) != nil else {
                        throw AgentWorkflowError("Convert \(attachment.name) before starting.")
                    }
                    guard capabilities.mediaTypes.contains(attachment.mediaType) else {
                        throw AgentWorkflowError("\(roleName) cannot read \(attachment.name) in its current format. Convert it before starting.")
                    }
                }
            }
        }
    }

    package func interactionMigrationAttachments(_ ids: Set<UUID>) throws -> [AgentWorkflowAttachmentFile] {
        try attachmentFiles(Array(ids), instance: nil)
    }

    private func attachmentFiles(_ ids: [UUID], instance: AgentWorkflowInstance?) throws -> [AgentWorkflowAttachmentFile] {
        try attachmentMetadata(ids).map { attachment in
            guard let ext = Self.fileExtension(for: attachment.mediaType) else {
                throw AgentWorkflowError("Convert \(attachment.name) before starting.")
            }
            if let instance, instance.capabilities?.mediaTypes.contains(attachment.mediaType) != true {
                throw AgentWorkflowError("\(instance.displayName) cannot read \(attachment.name) in its current format. Convert it before starting.")
            }
            return .init(attachment: attachment, url: attachmentDirectory(attachment.id).appendingPathComponent("content.\(ext)"))
        }
    }

    /// Paired operators can import files, but cannot choose a Host destination.
    /// Agents only receive the attachments named by their authorized invocation.
    package func uploadAttachment(_ operation: AgentWorkflowAttachmentUpload) async throws -> (offset: Int, attachment: AgentWorkflowAttachment?) {
        try Task.checkCancellation()
        guard !attachmentUploadsClosed else { throw AgentWorkflowError("Workflow uploads are shutting down.") }
        if case let .image(id, name, mediaType, data, checksum) = operation {
            guard
                ["image/png", "image/jpeg"].contains(mediaType), !data.isEmpty,
                data.count <= SendDroppedFiles.maxRawBytes else {
                throw AgentWorkflowError("Choose a supported image within the terminal image transfer limit.")
            }
            do {
                _ = try await uploadAttachment(.begin(id: id, name: name, mediaType: mediaType, size: data.count))
                for offset in stride(from: 0, to: data.count, by: AgentWorkflowWire.attachmentChunkBytes) {
                    let end = min(data.count, offset + AgentWorkflowWire.attachmentChunkBytes)
                    _ = try await uploadAttachment(.append(id: id, offset: offset, data: data.subdata(in: offset..<end)))
                }
                return try await uploadAttachment(.finish(id: id, sha256: checksum))
            } catch {
                _ = try? await uploadAttachment(.cancel(id: id))
                throw error
            }
        }
        let id = operation.id
        guard busyAttachmentUploads.insert(id).inserted else {
            throw AgentWorkflowError("An operation for this attachment is already in progress.")
        }
        defer { busyAttachmentUploads.remove(id) }
        do {
            if let existing = try load().attachments?.first(where: { $0.id == id }) {
                // A lost finish reply may be retried, but never overwrite a snapshot.
                if case let .finish(_, hash) = operation, hash == existing.sha256 {
                    return (Int(existing.byteCount), existing)
                }
                if case .cancel = operation {
                    return (0, nil)
                }
                throw AgentWorkflowError("This attachment has already been imported.")
            }
            switch operation {
            case .image:
                throw AgentWorkflowError("The image import could not be processed.")
            case let .begin(_, name, mediaType, size):
                guard
                    pendingAttachments[id] == nil, pendingAttachments.count < 4,
                    RoomDirectoryName.isValid(name), name.utf8.count <= 256,
                    !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                    let ext = Self.fileExtension(for: mediaType),
                    size > 0, size <= FileBrowserLimits.maximumUploadBytes else {
                    throw AgentWorkflowError("Choose a supported image, audio, video or text file up to 1 GiB. Wait for other uploads to finish.")
                }
                let directory = attachmentDirectory(id)
                // A caller-supplied UUID must not adopt a leftover partial file.
                guard !FileManager.default.fileExists(atPath: directory.path) else {
                    throw AgentWorkflowError("This upload identity was already used. Import the file again.")
                }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                pendingAttachments[id] = .init(name: name, mediaType: mediaType, size: size)
                _ = try await attachmentUploads.request(.begin(id: id, directory: directory.path, name: "content.\(ext)", size: size))
                guard !attachmentUploadsClosed else { throw CancellationError() }
                startAttachmentExpiry()
                return (0, nil)
            case let .append(_, offset, data):
                guard pendingAttachments[id] != nil, data.count <= AgentWorkflowWire.attachmentChunkBytes else {
                    throw AgentWorkflowError("The attachment upload expired or its chunk is too large.")
                }
                guard case let .uploaded(next, _) = try await attachmentUploads.request(.append(id: id, offset: offset, data: data)) else {
                    throw AgentWorkflowError("The Host could not acknowledge the attachment chunk.")
                }
                guard !attachmentUploadsClosed else { throw CancellationError() }
                pendingAttachments[id]?.activity = .now
                return (next, nil)
            case let .finish(_, checksum):
                guard let pending = pendingAttachments[id] else {
                    throw AgentWorkflowError("The attachment upload expired. Import it again.")
                }
                _ = try await attachmentUploads.request(.finish(id: id, sha256: checksum))
                try Task.checkCancellation()
                guard !attachmentUploadsClosed else { throw CancellationError() }
                let attachment = AgentWorkflowAttachment(
                    id: id,
                    name: pending.name,
                    mediaType: pending.mediaType,
                    byteCount: Int64(pending.size),
                    sha256: checksum
                )
                // Reload after the I/O await; never overwrite concurrent run edits.
                var archive = try load()
                archive.attachments = (archive.attachments ?? []) + [attachment]
                try commit(archive)
                pendingAttachments.removeValue(forKey: id)
                return (pending.size, attachment)
            case .cancel:
                await cancelAttachmentUpload(id)
                return (0, nil)
            }
        } catch {
            // Only delete a directory this upload created, never an existing file.
            await cancelAttachmentUpload(id)
            throw error
        }
    }

    package func discardAttachments(_ ids: [UUID]) throws {
        guard ids.count <= AgentWorkflowWire.maximumAttachments else {
            throw AgentWorkflowError("Remove up to 32 unused attachments at a time.")
        }
        let archive = try load()
        let available = Set((archive.attachments ?? []).map(\.id))
        guard Set(ids).intersection(available).isSubset(of: removableAttachments(Set(ids), in: archive)) else {
            throw AgentWorkflowError("An attachment is still used by a workflow or run. Remove that reference first.")
        }
        try removeUnreferencedAttachments(Set(ids))
    }

    /// Persist removal of references first. A disk cleanup error must not undo a
    /// completed edit; retain its descriptor so cleanup can be retried explicitly.
    package func cleanUnreferencedAttachments(_ candidates: Set<UUID>) {
        do { try removeUnreferencedAttachments(candidates) }
        catch { Self.attachmentLogger.error("Could not remove unused workflow attachments: \(error.localizedDescription)") }
    }

    package func referencedAttachments(in archive: AgentWorkflowArchive) -> Set<UUID> {
        let direct = archive.definitions.reduce(into: Set<UUID>()) { $0.formUnion($1.attachmentIDs) }
            .union(archive.runs.reduce(into: Set<UUID>()) { $0.formUnion($1.attachmentIDs) })
        return direct.union((archive.attachments ?? []).filter { direct.contains($0.id) }.compactMap { $0.conversion?.sourceID })
    }

    private func removableAttachments(_ candidates: Set<UUID>, in archive: AgentWorkflowArchive) -> Set<UUID> {
        let items = archive.attachments ?? []
        let originals = items.filter { candidates.contains($0.id) }.compactMap { $0.conversion?.sourceID }
        let unused = candidates.union(originals).subtracting(referencedAttachments(in: archive))
        // Other imported conversions may belong to unsaved drafts. Preserve
        // their original even when no saved workflow currently references them.
        let retainedSources = items.filter { !unused.contains($0.id) }.compactMap { $0.conversion?.sourceID }
        return unused.subtracting(retainedSources)
    }

    private func removeUnreferencedAttachments(_ candidates: Set<UUID>) throws {
        var archive = try load()
        let unused = removableAttachments(candidates, in: archive)
        for attachment in archive.attachments ?? [] where unused.contains(attachment.id) {
            let directory = attachmentDirectory(attachment.id)
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        }
        archive.attachments?.removeAll { unused.contains($0.id) }
        try commit(archive)
    }

    private func startAttachmentExpiry() {
        guard attachmentExpiry == nil else { return }
        attachmentExpiry = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let active = await self?.expireAttachmentUploads(), active else { return }
            }
        }
    }

    @discardableResult
    package func expireAttachmentUploads(now: ContinuousClock.Instant = .now) async -> Bool {
        let expired = pendingAttachments.filter { now - $0.value.activity >= .seconds(60) && !busyAttachmentUploads.contains($0.key) }.map(\.key)
        for id in expired {
            busyAttachmentUploads.insert(id)
            await cancelAttachmentUpload(id)
            busyAttachmentUploads.remove(id)
        }
        if pendingAttachments.isEmpty {
            attachmentExpiry = nil
        }
        return !pendingAttachments.isEmpty
    }

    private func cancelAttachmentUpload(_ id: UUID) async {
        guard pendingAttachments.removeValue(forKey: id) != nil else { return }
        do {
            _ = try await attachmentUploads.request(.cancel(id: id))
        } catch { Self.attachmentLogger.error("Could not close an incomplete workflow upload: \(error.localizedDescription)") }
        do { try FileManager.default.removeItem(at: attachmentDirectory(id)) }
        catch { Self.attachmentLogger.error("Could not discard an incomplete workflow attachment: \(error.localizedDescription)") }
    }

    package func shutdownAttachmentUploads() async {
        attachmentUploadsClosed = true
        attachmentExpiry?.cancel()
        attachmentExpiry = nil
        for id in Array(pendingAttachments.keys) where !busyAttachmentUploads.contains(id) {
            await cancelAttachmentUpload(id)
        }
        await attachmentUploads.shutdown()
    }

    private static func fileExtension(for mediaType: String) -> String? {
        switch mediaType {
        case "image/png": "png"
        case "image/jpeg": "jpg"
        case "audio/wav",
             "audio/x-wav": "wav"
        case "audio/mpeg": "mp3"
        case "audio/mp4",
             "audio/x-m4a": "m4a"
        case "video/mp4": "mp4"
        case "video/quicktime": "mov"
        case "text/plain",
             "text/markdown": "txt"
        default: nil
        }
    }
}
