import CtrlxNetworking
import Foundation

public enum FileBrowserError: LocalizedError, Sendable {
    case message(String)
    public var errorDescription: String? {
        switch self { case let .message(message): message }
    }
}

@MainActor
public struct FileBrowserSource {
    public let id: String
    public let paneID: String?
    public let connectionID: UUID?
    public let unavailableReason: String?
    public let downloadUnavailableReason: String?
    public let uploadUnavailableReason: String?
    public let markdownEditingUnavailableReason: String?
    public let creationUnavailableReason: String?
    public let createDirectory: (@MainActor (CreateRoomDirectory) async throws -> String)?
    /// Only local Host sources provide this. Remote paths must never become Viewer file URLs.
    public let localFileURL: (@MainActor (FileBrowserEntry) async throws -> URL)?
    /// In-process Host preview read; remote sources keep the bounded wire chunks.
    public let localPreview: (@MainActor (FileBrowserEntry) async throws -> Data)?
    /// Negotiated per-chunk download size (adapted to Host + Relay transport capability).
    public let downloadChunkBytes: Int
    /// Maximum concurrent download chunks allowed for this source (adapted to transport capability).
    public let downloadWindowChunks: Int
    /// Initial in-flight download chunks before measured throughput confirms higher concurrency is safe.
    public let initialDownloadWindowChunks: Int
    /// Optional live policy resolver consulted when starting and replenishing a download (adapts to in-session Relay rate updates).
    public let downloadPolicy: (@MainActor () -> DownloadWindowPolicy)?
    /// Optional sized download entrypoint carrying the negotiated `maxChunkBytes` hint.
    public let downloadChunk: (@MainActor (_ path: String, _ offset: Int, _ revision: String, _ maxBytes: Int) async throws -> FileBrowserResponse)?
    public let request: @MainActor (FileBrowserOperation) async throws -> FileBrowserResponse

    public init(
        id: String,
        paneID: String?,
        unavailableReason: String? = nil,
        downloadUnavailableReason: String? = nil,
        uploadUnavailableReason: String? = nil,
        markdownEditingUnavailableReason: String? = nil,
        creationUnavailableReason: String? = nil,
        connectionID: UUID? = nil,
        createDirectory: (@MainActor (CreateRoomDirectory) async throws -> String)? = nil,
        localFileURL: (@MainActor (FileBrowserEntry) async throws -> URL)? = nil,
        localPreview: (@MainActor (FileBrowserEntry) async throws -> Data)? = nil,
        downloadChunkBytes: Int = FileBrowserLimits.chunkBytes,
        downloadWindowChunks: Int = FileBrowserLimits.downloadWindowChunks,
        initialDownloadWindowChunks: Int? = nil,
        downloadPolicy: (@MainActor () -> DownloadWindowPolicy)? = nil,
        downloadChunk: (@MainActor (_ path: String, _ offset: Int, _ revision: String, _ maxBytes: Int) async throws -> FileBrowserResponse)? = nil,
        request: @escaping @MainActor (FileBrowserOperation) async throws -> FileBrowserResponse
    ) {
        self.id = id
        self.paneID = paneID
        self.connectionID = connectionID
        self.unavailableReason = unavailableReason
        self.downloadUnavailableReason = downloadUnavailableReason
        self.uploadUnavailableReason = uploadUnavailableReason
        self.markdownEditingUnavailableReason = markdownEditingUnavailableReason
        self.creationUnavailableReason = creationUnavailableReason ?? (createDirectory == nil ? "Folder creation is unavailable on this Host." : nil)
        self.createDirectory = createDirectory
        self.localFileURL = localFileURL
        self.localPreview = localPreview
        self.downloadChunkBytes = max(FileBrowserLimits.chunkBytes, min(downloadChunkBytes, FileBrowserLimits.largeDownloadChunkBytes))
        let clampedWindow = max(1, min(downloadWindowChunks, FileBrowserLimits.downloadWindowChunks))
        self.downloadWindowChunks = clampedWindow
        self.initialDownloadWindowChunks = max(1, min(initialDownloadWindowChunks ?? clampedWindow, clampedWindow))
        self.downloadPolicy = downloadPolicy
        self.downloadChunk = downloadChunk
        self.request = request
    }

    /// Selects a safe per-chunk size and pipeline depth from the negotiated
    /// transport window and Host capability so low-rate accounts (e.g. 0.5 Mbps)
    /// never queue more bytes than can complete inside the 30s chunk timeout,
    /// while high-rate links scale up to 4 × 512 KiB.
    public struct DownloadWindowPolicy: Sendable, Equatable {
        public let chunkBytes: Int
        public let initialWindowChunks: Int
        public let maximumWindowChunks: Int
    }

    public nonisolated static func downloadWindowPolicy(
        transport: RelayTransportConfig,
        hostChunkBytes: Int
    ) -> DownloadWindowPolicy {
        let hostCap = max(FileBrowserLimits.chunkBytes, min(hostChunkBytes, FileBrowserLimits.largeDownloadChunkBytes))
        guard transport.isExpanded else {
            // <= 2.5 Mbps or legacy Relay (64 KiB transport window): 2 × 128 KiB
            // saturates 2.5 Mbps up to ~800 ms RTT and finishes in ~4.2 s at 0.5 Mbps.
            return .init(chunkBytes: FileBrowserLimits.chunkBytes, initialWindowChunks: 2, maximumWindowChunks: 2)
        }
        if transport.windowBytes >= 1_048_576 {
            // High-rate / open Relay: start with 2 chunks (1 MiB, < 17 s even on a
            // 0.5 Mbps WAN) and ramp to 4 × 512 KiB once measured rate confirms margin.
            return .init(
                chunkBytes: hostCap,
                initialWindowChunks: 2,
                maximumWindowChunks: FileBrowserLimits.downloadWindowChunks
            )
        }
        return .init(
            chunkBytes: min(hostCap, 256 * 1_024),
            initialWindowChunks: 2,
            maximumWindowChunks: 3
        )
    }

    /// Callers check the same revision again after reading, either by absolute
    /// path in Files or by resolving the original workspace reference in Chat.
    package func previewBytes(for info: FileBrowserEntry, parallelReads: Bool = false) async throws -> Data {
        try Task.checkCancellation()
        let limit = info.kind == .text || info.kind == .markdown ? FileBrowserLimits.maximumTextBytes : FileBrowserLimits.maximumPreviewBytes
        guard info.kind != .unsupported, info.kind != .directory, info.size >= 0, info.size <= limit else {
            throw FileBrowserError.message("This format or size cannot be previewed here. Open it in another app.")
        }
        if let localPreview {
            let data = try await localPreview(info)
            guard data.count == info.size else { throw FileBrowserError.message("File changed. Refresh its preview.") }
            return data
        }
        let chunkSize = FileBrowserLimits.chunkBytes
        guard parallelReads, info.size > chunkSize else {
            return try await readPreviewRange(0..<info.size, info: info)
        }

        // Up to three independent ranges. All requests still pass through
        // the connection's shared four-slot Viewer file queue.
        let chunks = (info.size + chunkSize - 1) / chunkSize
        let first = (chunks + 2) / 3 * chunkSize
        let second = min(info.size, (2 * chunks + 2) / 3 * chunkSize)
        async let head = readPreviewRange(0..<first, info: info)
        async let middle = readPreviewRange(first..<second, info: info)
        async let tail = readPreviewRange(second..<info.size, info: info)
        var data = Data()
        data.reserveCapacity(info.size)
        try data.append(await head)
        try data.append(await middle)
        try data.append(await tail)
        return data
    }

    private func readPreviewRange(_ range: Range<Int>, info: FileBrowserEntry) async throws -> Data {
        var data = Data()
        data.reserveCapacity(range.count)
        while data.count < range.count {
            try Task.checkCancellation()
            let offset = range.lowerBound + data.count
            guard
                case let .chunk(chunk) = try await request(.read(path: info.path, offset: offset, revision: info.revision)),
                chunk.path == info.path, chunk.revision == info.revision, chunk.offset == offset,
                !chunk.data.isEmpty, chunk.data.count <= FileBrowserLimits.chunkBytes, chunk.data.count <= info.size - offset else {
                throw FileBrowserError.message("File changed or the Host returned an invalid file chunk. Refresh its preview.")
            }
            // After a short read, the next full chunk may cross a range boundary.
            data.append(chunk.data.prefix(range.count - data.count))
        }
        return data
    }

    public static func remote(
        hostID: String,
        paneID: String?,
        resourceSessionID: UUID? = nil,
        connection: ViewerConnection?
    ) -> Self {
        let reason: String? = if connection?.isHostConnected != true {
            "Host is offline. Reconnect to browse its files."
        } else if connection?.relayClient.hostSupportsFileBrowsing != true {
            "Update the Host Mac to browse files."
        } else {
            nil
        }
        let downloadReason = reason ?? (connection?.relayClient.hostSupportsFileDownloads == true ? nil : "Update the Host Mac to download files.")
        let uploadReason = reason ?? (connection?.relayClient.hostSupportsFileUploads == true ? nil : "Update the Host Mac to upload files.")
        let markdownEditingReason = reason ?? (connection?.relayClient.hostSupportsMarkdownEditing == true ? nil : "Update the Host Mac to edit Markdown files.")
        let creationReason = reason ?? (connection?.relayClient.hostSupportsDirectoryCreation == true ? nil : "Update the Host Mac to create folders.")
        let epoch = connection?.relayClient.fileTransferEpoch
        let policy = Self.downloadWindowPolicy(
            transport: connection?.relayClient.negotiatedTransportConfig ?? .legacyDefault,
            hostChunkBytes: connection?.relayClient.hostFileDownloadChunkBytes ?? FileBrowserLimits.chunkBytes
        )
        let inputBinding: ViewerWorkspaceInputBinding? = if let paneID, !paneID.isEmpty {
            connection?.relayClient.workspaceInputState.binding(paneID: paneID) ?? .unavailable
        } else {
            nil
        }
        @MainActor
        func sendBrowse(
            _ operation: FileBrowserOperation,
            maxChunkBytes: Int? = nil,
            timeout: TimeInterval? = nil
        ) async throws -> FileBrowserResponse {
            if let reason {
                throw FileBrowserError.message(reason)
            }
            guard let connection, connection.isHostConnected else { throw FileBrowserError.message("Host is offline.") }
            if case .upload = operation {
                if let uploadReason {
                    throw FileBrowserError.message(uploadReason)
                }
                guard connection.relayClient.fileTransferEpoch == epoch else { throw FileBrowserError.message("Upload connection changed. Choose the files again.") }
            }
            guard connection.relayClient.fileTransferEpoch == epoch else { throw FileBrowserError.message("Host connection changed. Try again.") }
            try Task.checkCancellation()
            let binding = operation.usesSourcePane ? inputBinding : nil
            let effectiveTimeout: TimeInterval = if let timeout {
                timeout
            } else if case .download = operation {
                FileBrowserLimits.downloadChunkTimeout
            } else {
                10
            }
            let response = try await connection.relayClient.sendCommand(
                BrowseFiles(operation, resourceSessionID: resourceSessionID, maxChunkBytes: maxChunkBytes),
                paneId: paneID ?? "",
                timeout: effectiveTimeout,
                inputBinding: binding
            ).get()
            try Task.checkCancellation()
            guard connection.relayClient.fileTransferEpoch == epoch else { throw FileBrowserError.message("Host connection changed. Try again.") }
            if let binding, let paneID {
                _ = try binding.expectedPane(current: connection.relayClient.workspaceInputState.binding(paneID: paneID))
            }
            guard let files = response.fileBrowser else { throw FileBrowserError.message("The Host returned no file data.") }
            return files
        }
        return Self(
            id: hostID,
            paneID: paneID,
            unavailableReason: reason,
            downloadUnavailableReason: downloadReason,
            uploadUnavailableReason: uploadReason,
            markdownEditingUnavailableReason: markdownEditingReason,
            creationUnavailableReason: creationReason,
            connectionID: epoch,
            createDirectory: { request in
                if let creationReason {
                    throw FileBrowserError.message(creationReason)
                }
                guard let connection, connection.isHostConnected, connection.relayClient.fileTransferEpoch == epoch else {
                    throw FileBrowserError.message("Host connection changed. Try again.")
                }
                try Task.checkCancellation()
                let response = try await connection.sendCommand(request, paneId: "", timeout: 10).get()
                guard let directory = response.createdDirectory else { throw FileBrowserError.message("Missing created directory. Refresh before retrying.") }
                return directory
            },
            downloadChunkBytes: policy.chunkBytes,
            downloadWindowChunks: policy.maximumWindowChunks,
            initialDownloadWindowChunks: policy.initialWindowChunks,
            downloadPolicy: { [weak connection] in
                Self.downloadWindowPolicy(
                    transport: connection?.relayClient.negotiatedTransportConfig ?? .legacyDefault,
                    hostChunkBytes: connection?.relayClient.hostFileDownloadChunkBytes ?? FileBrowserLimits.chunkBytes
                )
            },
            downloadChunk: { path, offset, revision, maxBytes in
                let hint = maxBytes > FileBrowserLimits.chunkBytes ? maxBytes : nil
                return try await sendBrowse(
                    .download(path: path, offset: offset, revision: revision),
                    maxChunkBytes: hint,
                    timeout: FileBrowserLimits.downloadChunkTimeout
                )
            }
        ) { operation in
            try await sendBrowse(operation)
        }
    }
}
