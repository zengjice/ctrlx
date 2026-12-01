import CryptoKit
import CtrlxNetworking
import Dependencies
import Foundation
import os

public extension AgentWorkflowEndpoint {
    /// The reader owns a coordinated file snapshot. Chunks stay small enough
    /// for the workflow envelope even when JSON escapes every Base64 slash.
    func importAttachment(
        from url: URL, mediaType: String, hostID: UUID,
        onProgress: @MainActor (Int, Int) -> Void = { _, _ in }
    ) async throws -> AgentWorkflowAttachment {
        @Dependency(FileBrowserUploadReader.self) var reader
        let file = try await reader.open(url)
        return try await importAttachment(
            file, mediaType: mediaType, hostID: hostID,
            read: { try await reader.read(file.id) }, finish: { try await reader.finish(file.id) },
            close: { await reader.close(file.id) }, onProgress: onProgress
        )
    }

    internal func importImage(
        _ image: AgentWorkflowImage, hostID: UUID,
        onProgress: @MainActor (Int, Int) -> Void = { _, _ in }
    ) async throws -> AgentWorkflowAttachment {
        let file = FileBrowserUploadFile(id: UUID(), name: image.name, size: image.data.count)
        let operation = ManageAgentWorkflows.Operation.uploadAttachment(.image(
            id: file.id, name: image.name, mediaType: image.mediaType, data: image.data, sha256: image.sha256
        ))
        if try JSONEncoder().encode(ManageAgentWorkflows(operation, expectedHostID: hostID)).count <= AgentWorkflowWire.imageEncodedBytes {
            do {
                onProgress(0, file.size)
                let response = try await request(operation, hostID: hostID)
                guard
                    response.uploadedOffset == file.size, let attachment = response.attachments?.first,
                    response.attachments?.count == 1, attachment.id == file.id,
                    attachment.name == image.name, attachment.mediaType == image.mediaType,
                    attachment.byteCount == file.size, attachment.sha256 == image.sha256 else {
                    throw AgentWorkflowError("The Host returned an invalid image receipt.")
                }
                try Task.checkCancellation()
                onProgress(file.size, file.size)
                return attachment
            } catch {
                await Task {
                    do {
                        _ = try await request(.uploadAttachment(.cancel(id: file.id)), hostID: hostID)
                        _ = try await request(.discardAttachments([file.id]), hostID: hostID)
                    } catch { Logger(subsystem: "com.jicezeng.ctrlx", category: "WorkflowUploads").debug("Could not clean up a workflow image: \(error.localizedDescription)") }
                }.value
                throw error
            }
        }
        var cursor = 0
        return try await importAttachment(
            file, mediaType: image.mediaType, hostID: hostID,
            read: {
                let end = min(cursor + FileBrowserLimits.chunkBytes, image.data.count)
                defer { cursor = end }
                return image.data.subdata(in: cursor..<end)
            }, finish: { image.sha256 }, close: { }, onProgress: onProgress
        )
    }

    private func importAttachment(
        _ file: FileBrowserUploadFile, mediaType: String, hostID: UUID,
        read: @MainActor () async throws -> Data, finish: @MainActor () async throws -> String,
        close: @MainActor () async -> Void, onProgress: @MainActor (Int, Int) -> Void
    ) async throws -> AgentWorkflowAttachment {
        var result: Result<AgentWorkflowAttachment, any Error>
        do {
            try Task.checkCancellation()
            try await uploadAcknowledgement(.begin(id: file.id, name: file.name, mediaType: mediaType, size: file.size), offset: 0, hostID: hostID)
            var offset = 0
            onProgress(0, file.size)
            while offset < file.size {
                try Task.checkCancellation()
                let chunk = try await read()
                guard !chunk.isEmpty, chunk.count <= FileBrowserLimits.chunkBytes, chunk.count <= file.size - offset else {
                    throw AgentWorkflowError("The source file returned an invalid chunk.")
                }
                for start in stride(from: 0, to: chunk.count, by: AgentWorkflowWire.attachmentChunkBytes) {
                    try Task.checkCancellation()
                    let end = min(chunk.count, start + AgentWorkflowWire.attachmentChunkBytes)
                    let data = chunk.subdata(in: start..<end)
                    try await uploadAcknowledgement(.append(id: file.id, offset: offset, data: data), offset: offset + data.count, hostID: hostID)
                    offset += data.count
                    onProgress(offset, file.size)
                }
            }
            let checksum = try await finish()
            let response = try await request(.uploadAttachment(.finish(id: file.id, sha256: checksum)), hostID: hostID)
            guard
                response.uploadedOffset == file.size,
                let attachment = response.attachments?.first, response.attachments?.count == 1,
                attachment.id == file.id, attachment.name == file.name, attachment.mediaType == mediaType,
                attachment.byteCount == file.size, attachment.sha256 == checksum else {
                throw AgentWorkflowError("The Host returned an invalid attachment receipt.")
            }
            try Task.checkCancellation()
            result = .success(attachment)
        } catch { result = .failure(error) }
        await close()
        if Task.isCancelled {
            result = .failure(CancellationError())
        }
        if case .failure = result {
            // Cleanup must run even when the view's task was cancelled. A lost
            // finish reply may leave a committed import, so also remove that
            // unused import. The Host refuses to remove any referenced file.
            await Task {
                let logger = Logger(subsystem: "com.jicezeng.ctrlx", category: "WorkflowUploads")
                do {
                    _ = try await request(.uploadAttachment(.cancel(id: file.id)), hostID: hostID)
                    _ = try await request(.discardAttachments([file.id]), hostID: hostID)
                } catch { logger.debug("Could not clean up a workflow import: \(error.localizedDescription)") }
            }.value
        }
        return try result.get()
    }

    static func attachmentMediaType(for url: URL) throws -> String {
        switch url.pathExtension.lowercased() {
        case "png": "image/png"
        case "jpg",
             "jpeg": "image/jpeg"
        case "txt": "text/plain"
        case "md",
             "markdown": "text/markdown"
        case "wav": "audio/wav"
        case "mp3": "audio/mpeg"
        case "m4a": "audio/mp4"
        case "mp4": "video/mp4"
        case "mov": "video/quicktime"
        default: throw AgentWorkflowError("Choose PNG, JPEG, TXT, Markdown, WAV, MP3, M4A, MP4 or MOV files.")
        }
    }

    func attachments(_ ids: [UUID], hostID: UUID) async throws -> [AgentWorkflowAttachment] {
        guard !ids.isEmpty else { return [] }
        let response = try await request(.attachments(ids), hostID: hostID)
        guard let attachments = response.attachments, attachments.map(\.id) == ids else {
            throw AgentWorkflowError("The Host returned incomplete attachment information.")
        }
        return attachments
    }

    func imageData(_ attachment: AgentWorkflowAttachment, hostID: UUID) async throws -> Data {
        guard
            ["image/png", "image/jpeg"].contains(attachment.mediaType),
            attachment.byteCount > 0, attachment.byteCount <= AgentWorkflowImage.maximumBytes else {
            throw AgentWorkflowError("This attachment is not a supported workflow image.")
        }
        let information = try await request(.attachments([attachment.id]), hostID: hostID)
        guard information.supportsAttachmentReading == true else {
            throw AgentWorkflowError("Update the Host Mac to display workflow images.")
        }
        guard information.attachments == [attachment] else {
            throw AgentWorkflowError("The workflow attachment changed. Reopen this run to load it again.")
        }
        var data = Data()
        while data.count < attachment.byteCount {
            try Task.checkCancellation()
            let response = try await request(.attachmentChunk(id: attachment.id, offset: data.count), hostID: hostID)
            guard
                let chunk = response.attachmentChunk, chunk.id == attachment.id, chunk.offset == data.count,
                !chunk.data.isEmpty, chunk.data.count <= AgentWorkflowWire.attachmentChunkBytes,
                chunk.data.count <= Int(attachment.byteCount) - data.count else {
                throw AgentWorkflowError("The Host returned an invalid workflow image chunk.")
            }
            data.append(chunk.data)
        }
        try Task.checkCancellation()
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == attachment.sha256 else {
            throw AgentWorkflowError("The workflow image checksum did not match.")
        }
        return data
    }

    private func uploadAcknowledgement(_ operation: AgentWorkflowAttachmentUpload, offset: Int, hostID: UUID) async throws {
        let response = try await request(.uploadAttachment(operation), hostID: hostID)
        guard response.uploadedOffset == offset, response.attachments == nil else {
            throw AgentWorkflowError("The Host returned an invalid attachment offset.")
        }
    }
}
