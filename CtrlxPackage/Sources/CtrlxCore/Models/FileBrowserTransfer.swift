import CtrlxNetworking
import Dependencies
import Foundation
import Observation

@MainActor @Observable
final package class FileBrowserTransfer {
    package private(set) var isPreparing = false
    package private(set) var receivedBytes = 0
    package private(set) var totalBytes = 0
    package private(set) var bytesPerSecond: Double?
    @ObservationIgnored @Dependency(FileBrowserDownloadClient.self) private var downloads
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var fileLease: FileBrowserDownloadLease?

    package init() { }

    package static func formattedSpeed(_ bytesPerSecond: Double) -> String {
        let rate = Int64(max(0, bytesPerSecond).rounded())
        return "\(ByteCountFormatter.string(fromByteCount: rate, countStyle: .file))/s"
    }

    package static func progressText(receivedBytes: Int, totalBytes: Int, bytesPerSecond: Double?) -> String {
        let received = ByteCountFormatter.string(fromByteCount: Int64(receivedBytes), countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .file)
        if let bytesPerSecond, bytesPerSecond > 0 {
            return "\(received) / \(total) · \(formattedSpeed(bytesPerSecond))"
        }
        return "\(received) / \(total)"
    }

    /// Computes a safe concurrent chunk count so total in-flight bytes complete
    /// within ~12 s (2.5x safety margin inside the 30 s per-chunk timeout).
    package nonisolated static func adaptiveWindowChunks(
        measuredBytesPerSecond: Double,
        chunkSize: Int,
        maximumWindowChunks: Int
    ) -> Int {
        guard measuredBytesPerSecond > 0, chunkSize > 0 else { return 1 }
        let targetBytes = measuredBytesPerSecond * 12
        let rateWindow = max(1, Int((targetBytes / Double(chunkSize)).rounded(.down)))
        return max(1, min(maximumWindowChunks, rateWindow))
    }

    package func fileForOpening(
        path: String,
        source: FileBrowserSource,
        maximumRemoteBytes: Int = FileBrowserLimits.maximumDownloadBytes
    ) async throws -> URL {
        try Task.checkCancellation()
        let token = UUID()
        generation = token
        isPreparing = true
        receivedBytes = 0
        totalBytes = 0
        bytesPerSecond = nil
        defer {
            if generation == token {
                isPreparing = false
            }
        }
        if let reason = source.unavailableReason {
            throw FileBrowserError.message(reason)
        }
        if source.localFileURL == nil, let reason = source.downloadUnavailableReason {
            throw FileBrowserError.message(reason)
        }
        guard case let .info(info) = try await source.request(.info(path: path)) else {
            throw FileBrowserError.message("Missing file information.")
        }
        try Task.checkCancellation()
        if let localFileURL = source.localFileURL {
            let url = try await localFileURL(info)
            try Task.checkCancellation()
            fileLease = nil
            return url
        }
        let limit = min(maximumRemoteBytes, FileBrowserLimits.maximumDownloadBytes)
        guard info.kind != .directory, info.size >= 0, info.size <= limit else {
            let size = ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .binary)
            throw FileBrowserError.message("Only files up to \(size) can be downloaded here. Use Download and Open for larger preview files.")
        }
        totalBytes = info.size
        let url = try await downloads.begin(info.name, info.size)
        struct PendingChunk {
            let offset: Int
            let requestedBytes: Int
            let expectedBytes: Int
            let task: Task<FileBrowserResponse, any Error>
        }

        func sanitizedPolicy() -> FileBrowserSource.DownloadWindowPolicy {
            let livePolicy = source.downloadPolicy?()
            let chunkBytes = max(
                FileBrowserLimits.chunkBytes,
                min(livePolicy?.chunkBytes ?? source.downloadChunkBytes, FileBrowserLimits.largeDownloadChunkBytes)
            )
            let maxWindow = max(
                1,
                min(livePolicy?.maximumWindowChunks ?? source.downloadWindowChunks, FileBrowserLimits.downloadWindowChunks)
            )
            let initialWindow = max(
                1,
                min(livePolicy?.initialWindowChunks ?? source.initialDownloadWindowChunks, maxWindow)
            )
            return .init(chunkBytes: chunkBytes, initialWindowChunks: initialWindow, maximumWindowChunks: maxWindow)
        }

        let initialPolicy = sanitizedPolicy()
        var currentWindowSize = initialPolicy.initialWindowChunks
        var pending: [PendingChunk] = []
        var pendingWrite: Task<Void, any Error>?
        var nextOffset = 0
        let startedAt = ContinuousClock.now
        var speedSamples: [(at: ContinuousClock.Instant, bytes: Int)] = [(startedAt, 0)]
        var lastSpeedPublishAt = startedAt

        func recordProgressAndAdaptWindow(
            offset: Int,
            at now: ContinuousClock.Instant,
            completed: Bool,
            policy: FileBrowserSource.DownloadWindowPolicy
        ) {
            guard offset > 0 else { return }
            speedSamples.append((now, offset))
            while speedSamples.count > 2, speedSamples[1].at.duration(to: now) >= .seconds(2) {
                speedSamples.removeFirst()
            }
            let elapsed = Self.seconds(speedSamples[0].at.duration(to: now))
            let delta = offset - speedSamples[0].bytes
            guard elapsed > 0, delta > 0 else {
                currentWindowSize = min(currentWindowSize, policy.maximumWindowChunks)
                return
            }
            let rate = Double(delta) / elapsed
            currentWindowSize = Self.adaptiveWindowChunks(
                measuredBytesPerSecond: rate,
                chunkSize: policy.chunkBytes,
                maximumWindowChunks: policy.maximumWindowChunks
            )
            let shouldPublish = completed
                || (elapsed >= 0.1 && (bytesPerSecond == nil || lastSpeedPublishAt.duration(to: now) >= .milliseconds(250)))
            if shouldPublish, generation == token {
                bytesPerSecond = rate
                lastSpeedPublishAt = now
            }
        }

        func requestChunk(at offset: Int, maxBytes: Int) -> Task<FileBrowserResponse, any Error> {
            Task {
                if let downloadChunk = source.downloadChunk {
                    return try await downloadChunk(info.path, offset, info.revision, maxBytes)
                }
                return try await source.request(.download(path: info.path, offset: offset, revision: info.revision))
            }
        }

        func fillWindow(policy: FileBrowserSource.DownloadWindowPolicy) {
            let effectiveWindow = max(1, min(currentWindowSize, policy.maximumWindowChunks))
            let maxInFlightBytes = policy.chunkBytes * effectiveWindow
            var inFlightBytes = pending.reduce(0) { $0 + $1.expectedBytes }
            while pending.count < effectiveWindow, nextOffset < info.size || (info.size == 0 && nextOffset == 0) {
                let offset = nextOffset
                let requestedBytes = policy.chunkBytes
                let expectedBytes = info.size == 0 ? 0 : min(requestedBytes, info.size - offset)
                // When a mid-download downgrade shrinks the byte budget below already-queued
                // larger chunks, let existing chunks drain before dispatching more.
                if !pending.isEmpty, inFlightBytes + expectedBytes > maxInFlightBytes {
                    break
                }
                nextOffset += requestedBytes
                inFlightBytes += expectedBytes
                pending.append(
                    PendingChunk(
                        offset: offset,
                        requestedBytes: requestedBytes,
                        expectedBytes: expectedBytes,
                        task: requestChunk(at: offset, maxBytes: requestedBytes)
                    )
                )
            }
        }

        let appendChunk = downloads.append
        do {
            var offset = 0
            fillWindow(policy: initialPolicy)
            repeat {
                try Task.checkCancellation()
                guard let next = pending.first, next.offset == offset else {
                    throw FileBrowserError.message("Invalid download offset.")
                }
                let response: FileBrowserResponse
                do {
                    response = try await withTaskCancellationHandler {
                        try await next.task.value
                    } onCancel: {
                        next.task.cancel()
                    }
                } catch ViewerRelayClientError.timeout {
                    let livePolicy = sanitizedPolicy()
                    guard livePolicy.chunkBytes < next.requestedBytes else {
                        throw ViewerRelayClientError.timeout
                    }
                    // A pre-downgrade larger chunk timed out after a live rate drop; cancel any
                    // remaining speculative requests and resume from `offset` at the smaller size.
                    for speculative in pending {
                        speculative.task.cancel()
                    }
                    for speculative in pending {
                        _ = await speculative.task.result
                    }
                    pending.removeAll()
                    nextOffset = offset
                    currentWindowSize = min(livePolicy.initialWindowChunks, livePolicy.maximumWindowChunks)
                    try Task.checkCancellation()
                    fillWindow(policy: livePolicy)
                    continue
                }
                guard
                    case let .chunk(chunk) = response,
                    chunk.path == info.path, chunk.revision == info.revision, chunk.offset == offset,
                    !chunk.data.isEmpty || info.size == 0,
                    chunk.data.count <= next.expectedBytes else {
                    throw FileBrowserError.message("File changed or the Host returned an invalid download chunk.")
                }
                pending.removeFirst()
                offset += chunk.data.count
                // Older Hosts or partial reads can return fewer bytes than requested.
                // Discard speculation beyond the actual offset before replenishing.
                if chunk.data.count < next.expectedBytes, offset < info.size {
                    for speculative in pending {
                        speculative.task.cancel()
                    }
                    for speculative in pending {
                        _ = await speculative.task.result
                    }
                    pending.removeAll()
                    nextOffset = offset
                }
                try Task.checkCancellation()
                let livePolicy = sanitizedPolicy()
                // Adapt pipeline depth from observed throughput and the latest link policy
                // BEFORE refilling so fast links ramp to 4x512 KiB while mid-download
                // downgrades stop replenishing oversized chunks.
                recordProgressAndAdaptWindow(offset: offset, at: .now, completed: offset == info.size, policy: livePolicy)
                // Replenish the network pipeline BEFORE disk write-behind so the next
                // chunk starts transferring while this chunk flushes to disk.
                fillWindow(policy: livePolicy)
                if let previousWrite = pendingWrite {
                    try await withTaskCancellationHandler {
                        try await previousWrite.value
                    } onCancel: {
                        previousWrite.cancel()
                    }
                    pendingWrite = nil
                }
                try Task.checkCancellation()
                let chunkData = chunk.data
                pendingWrite = Task {
                    try await appendChunk(url, chunkData)
                }
                if generation == token {
                    receivedBytes = offset
                }
            } while
                offset < info.size || !pending.isEmpty
            if let finalWrite = pendingWrite {
                try await withTaskCancellationHandler {
                    try await finalWrite.value
                } onCancel: {
                    finalWrite.cancel()
                }
                pendingWrite = nil
            }
            guard case let .info(current) = try await source.request(.info(path: info.path)), current.revision == info.revision else {
                throw FileBrowserError.message("File changed during download. Try again.")
            }
            try Task.checkCancellation()
            try await downloads.finish(url)
            try Task.checkCancellation()
            let lease = try await downloads.retain(url)
            if Task.isCancelled {
                await lease?.release()
                throw CancellationError()
            }
            fileLease = lease
            return url
        } catch {
            for next in pending {
                next.task.cancel()
            }
            for next in pending {
                _ = await next.task.result
            }
            pendingWrite?.cancel()
            if let pendingWrite {
                _ = await pendingWrite.result
            }
            if generation == token {
                bytesPerSecond = nil
            }
            await downloads.discard(url)
            throw error
        }
    }

    private static func seconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1E18
    }
}
