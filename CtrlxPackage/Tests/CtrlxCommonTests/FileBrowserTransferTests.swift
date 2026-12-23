import CtrlxNetworking
import Dependencies
import Foundation
import Synchronization
import Testing
@testable import CtrlxCommon

@MainActor
struct FileBrowserTransferTests {
    private func client(_ files: FileBrowserDownloads) -> FileBrowserDownloadClient {
        .init(
            begin: { try await files.begin(name: $0, size: $1) },
            append: { try await files.append($1, to: $0) },
            finish: { try await files.finish($0) },
            discard: { await files.discard($0) },
            retain: { try await files.retain($0) },
            maintain: { await files.maintain() },
            cacheInfo: { try await files.cacheInfo() },
            cleanCache: { try await files.cleanCache() }
        )
    }

    private func root() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-transfer-test-\(UUID())", isDirectory: true)
    }

    @Test(arguments: [0, FileBrowserLimits.chunkBytes + 7])
    func explicitDownloadWritesVerifiedChunksToDisk(size: Int) async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let data = Data(repeating: 7, count: size)
        let info = FileBrowserEntry(path: "/Host/movie.mp4", name: "movie.mp4", kind: .unsupported, size: size, revision: "1")
        var offsets: [Int] = []
        let source = FileBrowserSource(id: "remote", paneID: nil) { operation in
            if case .info = operation {
                return .info(info)
            }
            guard case let .download(path, offset, revision) = operation else { throw FileBrowserError.message("Expected export, not preview") }
            #expect(path == info.path && revision == info.revision)
            offsets.append(offset)
            return .chunk(.init(
                path: path,
                revision: revision,
                offset: offset,
                data: data.subdata(in: offset..<min(offset + FileBrowserLimits.chunkBytes, size))
            ))
        }
        try await withDependencies { $0[FileBrowserDownloadClient.self] = client(FileBrowserDownloads(root: root)) } operation: {
            let transfer = FileBrowserTransfer()
            let url = try await transfer.fileForOpening(path: info.path, source: source)
            #expect(url.path.hasPrefix(root.path + "/"))
            #expect(url.path != info.path)
            #expect(url.lastPathComponent == info.name)
            #expect(try Data(contentsOf: url) == data)
            #expect(transfer.receivedBytes == size)
            #expect(!transfer.isPreparing)
            #expect(offsets.sorted() == (size == 0 ? [0] : [0, FileBrowserLimits.chunkBytes]))
        }
    }

    @Test(arguments: [false, true])
    func boundedReadAheadPreservesOrderIncludingLegacyShortReads(shortReads: Bool) async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let size = FileBrowserLimits.chunkBytes * 3 + 17
        let contents = Data((0..<size).map { UInt8($0 % 251) })
        let info = FileBrowserEntry(path: "/Host/f.bin", name: "f.bin", kind: .unsupported, size: size, revision: "1")
        var active = 0, maximum = 0
        let source = FileBrowserSource(id: "pipeline", paneID: nil) { operation in
            if case .info = operation {
                return .info(info)
            }
            guard case let .download(path, offset, revision) = operation else { throw FileBrowserError.message("Unexpected read") }
            active += 1
            maximum = max(maximum, active)
            defer { active -= 1 }
            try await Task.sleep(for: .milliseconds(offset == 0 ? 40 : 5))
            let length = shortReads ? FileBrowserLimits.chunkBytes / 2 : FileBrowserLimits.chunkBytes
            return .chunk(.init(path: path, revision: revision, offset: offset, data: contents.subdata(in: offset..<min(offset + length, size))))
        }
        try await withDependencies { $0[FileBrowserDownloadClient.self] = client(FileBrowserDownloads(root: root)) } operation: {
            let transfer = FileBrowserTransfer()
            let url = try await transfer.fileForOpening(path: info.path, source: source)
            #expect(try Data(contentsOf: url) == contents)
            #expect(maximum == FileBrowserLimits.downloadWindowChunks)
            #expect(active == 0)
        }
    }

    @Test(arguments: ["revision", "offset", "oversized", "empty", "final-revision", "cancel", "disconnect"])
    func failedOrCancelledTransfersLeaveNoPartialCopy(failure: String) async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let info = FileBrowserEntry(path: "/Host/movie.mp4", name: "movie.mp4", kind: .unsupported, size: FileBrowserLimits.chunkBytes + 1, revision: "1")
        var metadataReads = 0
        let source = FileBrowserSource(id: "remote", paneID: nil) { operation in
            if case .info = operation {
                metadataReads += 1
                return .info(.init(
                    path: info.path,
                    name: info.name,
                    kind: info.kind,
                    size: info.size,
                    revision: metadataReads > 1 && failure == "final-revision" ? "changed" : "1"
                ))
            }
            guard case let .download(path, offset, revision) = operation else { throw FileBrowserError.message("Unexpected operation") }
            if offset > 0 {
                if failure == "cancel" {
                    throw CancellationError()
                }
                if failure == "disconnect" {
                    throw FileBrowserError.message("Host offline")
                }
            }
            return .chunk(.init(
                path: path,
                revision: failure == "revision" ? "changed" : revision,
                offset: failure == "offset" ? offset + 1 : offset,
                data: Data(repeating: 1, count: failure == "empty" ? 0 : failure == "oversized" ? FileBrowserLimits.chunkBytes + 1 : min(FileBrowserLimits.chunkBytes, info.size - offset))
            ))
        }
        try await withDependencies { $0[FileBrowserDownloadClient.self] = client(FileBrowserDownloads(root: root)) } operation: {
            let transfer = FileBrowserTransfer()
            await #expect(throws: (any Error).self) { try await transfer.fileForOpening(path: info.path, source: source) }
            #expect(!transfer.isPreparing)
            let remaining = try FileManager.default.contentsOfDirectory(atPath: root.path)
            #expect(remaining.isEmpty)
        }
    }

    @Test
    func nativeOpenBypassesDownloadAndLegacyHostFailsBeforeAnyRequest() async throws {
        let info = FileBrowserEntry(
            path: "/Host/movie.mp4",
            name: "movie.mp4",
            kind: .unsupported,
            size: FileBrowserLimits.maximumDownloadBytes + 1,
            revision: "1"
        )
        let local = FileBrowserSource(id: "local", paneID: nil, localFileURL: { _ in URL(fileURLWithPath: info.path) }) { operation in
            guard case .info = operation else { throw FileBrowserError.message("No download expected") }
            return .info(info)
        }
        let transfer = FileBrowserTransfer()
        #expect(try await transfer.fileForOpening(path: info.path, source: local).path == info.path)
        var calls = 0
        let remote = FileBrowserSource(id: "old-host", paneID: nil, downloadUnavailableReason: "Update the Host Mac") { _ in
            calls += 1
            return .info(info)
        }
        await #expect(throws: FileBrowserError.self) { try await transfer.fileForOpening(path: info.path, source: remote) }
        #expect(calls == 0)
        #expect(!transfer.isPreparing)
    }

    @Test
    func emptySpecialFileStillRequiresAValidatedHostRead() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = FileBrowserSource(id: "remote", paneID: nil) { operation in
            if case .info = operation {
                return .info(.init(path: "/Host/pipe", name: "pipe", kind: .unsupported, size: 0, revision: "1"))
            }
            throw FileBrowserError.message("Only regular files can be downloaded")
        }
        try await withDependencies { $0[FileBrowserDownloadClient.self] = client(FileBrowserDownloads(root: root)) } operation: {
            await #expect(throws: FileBrowserError.self) {
                try await FileBrowserTransfer().fileForOpening(path: "/Host/pipe", source: source)
            }
            let remaining = try FileManager.default.contentsOfDirectory(atPath: root.path)
            #expect(remaining.isEmpty)
        }
    }

    @Test
    func downloadStorageRejectsUnsafeNamesAndExpiresOnlyInactiveCopies() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileBrowserDownloads(root: root)
        for name in ["", ".", "..", "../escape.mp4", "/absolute.mp4"] {
            await #expect(throws: FileBrowserError.self) { try await files.begin(name: name, size: 0) }
        }
        let first = try await files.begin(name: "中文 视频.mp4", size: 3)
        try await files.append(Data([1, 2, 3]), to: first)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-48 * 60 * 60)], ofItemAtPath: first.deletingLastPathComponent().path)
        let second = try await files.begin(name: "second.mp4", size: 0)
        #expect(FileManager.default.fileExists(atPath: first.path), "Active downloads cannot be cleaned")
        try await files.finish(first)
        try await files.finish(second)
        #expect(try Data(contentsOf: first) == Data([1, 2, 3]), "Finishing must not delete a file still needed by another app")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-48 * 60 * 60)], ofItemAtPath: first.deletingLastPathComponent().path)
        let third = try await files.begin(name: "third.mp4", size: 0)
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(FileManager.default.fileExists(atPath: second.path))
        await files.discard(third)
        #expect(!FileManager.default.fileExists(atPath: third.path))
    }

    @Test
    func negotiated512KiBDownloadOverlapsWriteBehindAndReportsSpeed() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let chunkSize = FileBrowserLimits.largeDownloadChunkBytes
        let size = chunkSize * 5 + 321
        let contents = patternData(size: size)
        let info = FileBrowserEntry(path: "/Host/release.dmg", name: "release.dmg", kind: .unsupported, size: size, revision: "r9")
        let files = FileBrowserDownloads(root: root)
        let (writeGate, releaseWrite) = AsyncStream<Void>.makeStream()
        let firstWriteFinished = Mutex(false)
        let writeCount = Mutex(0)
        var sawFifthChunkBeforeFirstWriteFinished = false
        var active = 0
        var maximum = 0
        var requestedMaxBytes: [Int] = []

        let source = FileBrowserSource(
            id: "fast-host",
            paneID: nil,
            downloadChunkBytes: chunkSize,
            downloadChunk: { path, offset, revision, maxBytes in
                requestedMaxBytes.append(maxBytes)
                active += 1
                maximum = max(maximum, active)
                defer { active -= 1 }
                if offset == chunkSize * 4 {
                    sawFifthChunkBeforeFirstWriteFinished = !firstWriteFinished.withLock { $0 }
                    releaseWrite.yield()
                    releaseWrite.finish()
                }
                try await Task.sleep(for: .milliseconds(offset == 0 ? 40 : 15))
                let end = min(offset + maxBytes, size)
                return .chunk(.init(path: path, revision: revision, offset: offset, data: contents.subdata(in: offset..<end)))
            }
        ) { operation in
            guard case .info = operation else { throw FileBrowserError.message("Expected downloadChunk closure") }
            return .info(info)
        }

        let slowFirstWriteClient = FileBrowserDownloadClient(
            begin: { try await files.begin(name: $0, size: $1) },
            append: { url, data in
                let isFirst = writeCount.withLock { count -> Bool in
                    count += 1
                    return count == 1
                }
                if isFirst {
                    for await _ in writeGate {
                        break
                    }
                }
                try await files.append(data, to: url)
                if isFirst {
                    firstWriteFinished.withLock { $0 = true }
                }
            },
            finish: { try await files.finish($0) },
            discard: { await files.discard($0) },
            retain: { try await files.retain($0) },
            maintain: { await files.maintain() },
            cacheInfo: { try await files.cacheInfo() },
            cleanCache: { try await files.cleanCache() }
        )

        try await withDependencies { $0[FileBrowserDownloadClient.self] = slowFirstWriteClient } operation: {
            let transfer = FileBrowserTransfer()
            let url = try await transfer.fileForOpening(path: info.path, source: source)
            #expect(try Data(contentsOf: url) == contents)
            #expect(maximum == FileBrowserLimits.downloadWindowChunks)
            #expect(requestedMaxBytes.allSatisfy { $0 == chunkSize })
            #expect(sawFifthChunkBeforeFirstWriteFinished)
            let speed = try #require(transfer.bytesPerSecond)
            #expect(speed > 0)
            let text = FileBrowserTransfer.progressText(receivedBytes: size, totalBytes: size, bytesPerSecond: speed)
            #expect(text.contains("/s"))
        }
    }

    @Test
    func downloadWindowPolicyAdaptsAcrossLowMediumAndHighRateLinks() async throws {
        // 0.5 Mbps and 2.5 Mbps keep 2 × 128 KiB (256 KiB total: ~4.2 s at 0.5 Mbps << 30 s timeout).
        let slowTransport = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 500_000)
        let defaultTransport = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 2_500_000)
        let mediumTransport = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 10_000_000)
        let fastTransport = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 100_000_000)

        let slowPolicy = FileBrowserSource.downloadWindowPolicy(
            transport: slowTransport,
            hostChunkBytes: FileBrowserLimits.largeDownloadChunkBytes
        )
        #expect(slowPolicy == .init(chunkBytes: FileBrowserLimits.chunkBytes, initialWindowChunks: 2, maximumWindowChunks: 2))

        let defaultPolicy = FileBrowserSource.downloadWindowPolicy(
            transport: defaultTransport,
            hostChunkBytes: FileBrowserLimits.largeDownloadChunkBytes
        )
        #expect(defaultPolicy == .init(chunkBytes: FileBrowserLimits.chunkBytes, initialWindowChunks: 2, maximumWindowChunks: 2))

        let mediumPolicy = FileBrowserSource.downloadWindowPolicy(
            transport: mediumTransport,
            hostChunkBytes: FileBrowserLimits.largeDownloadChunkBytes
        )
        #expect(mediumPolicy == .init(chunkBytes: 256 * 1_024, initialWindowChunks: 2, maximumWindowChunks: 3))

        let fastPolicy = FileBrowserSource.downloadWindowPolicy(
            transport: fastTransport,
            hostChunkBytes: FileBrowserLimits.largeDownloadChunkBytes
        )
        #expect(fastPolicy == .init(chunkBytes: FileBrowserLimits.largeDownloadChunkBytes, initialWindowChunks: 2, maximumWindowChunks: 4))

        // Legacy Host advertising only 128 KiB chunks stays at 128 KiB even on 100 Mbps Relay.
        let legacyHostPolicy = FileBrowserSource.downloadWindowPolicy(
            transport: fastTransport,
            hostChunkBytes: FileBrowserLimits.chunkBytes
        )
        #expect(legacyHostPolicy.chunkBytes == FileBrowserLimits.chunkBytes)

        // Rate-driven window sizing keeps open-Relay-over-slow-WAN safe within the 30 s timeout.
        #expect(FileBrowserTransfer.adaptiveWindowChunks(measuredBytesPerSecond: 62_500, chunkSize: 512 * 1_024, maximumWindowChunks: 4) == 1)
        #expect(FileBrowserTransfer.adaptiveWindowChunks(measuredBytesPerSecond: 62_500, chunkSize: 128 * 1_024, maximumWindowChunks: 2) == 2)
        #expect(FileBrowserTransfer.adaptiveWindowChunks(measuredBytesPerSecond: 12_500, chunkSize: 128 * 1_024, maximumWindowChunks: 2) == 1)
        #expect(FileBrowserTransfer.adaptiveWindowChunks(measuredBytesPerSecond: 312_500, chunkSize: 128 * 1_024, maximumWindowChunks: 2) == 2)
        #expect(FileBrowserTransfer.adaptiveWindowChunks(measuredBytesPerSecond: 12_500_000, chunkSize: 512 * 1_024, maximumWindowChunks: 4) == 4)

        // End-to-end ramp test: fast policy starts with initialWindow=2, immediately ramps to 4 on fast chunks.
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let chunkSize = fastPolicy.chunkBytes
        let size = chunkSize * 6 + 19
        let contents = patternData(size: size)
        let info = FileBrowserEntry(path: "/Host/fast.dmg", name: "fast.dmg", kind: .unsupported, size: size, revision: "1")
        var active = 0
        var maximum = 0
        let fastSource = FileBrowserSource(
            id: "fast-ramp",
            paneID: nil,
            downloadChunkBytes: fastPolicy.chunkBytes,
            downloadWindowChunks: fastPolicy.maximumWindowChunks,
            initialDownloadWindowChunks: fastPolicy.initialWindowChunks,
            downloadChunk: { path, offset, revision, maxBytes in
                active += 1
                maximum = max(maximum, active)
                defer { active -= 1 }
                try await Task.sleep(for: .milliseconds(offset == 0 ? 10 : 35))
                let end = min(offset + maxBytes, size)
                return .chunk(.init(path: path, revision: revision, offset: offset, data: contents.subdata(in: offset..<end)))
            }
        ) { operation in
            guard case .info = operation else { throw FileBrowserError.message("Unexpected operation") }
            return .info(info)
        }
        try await withDependencies { $0[FileBrowserDownloadClient.self] = client(FileBrowserDownloads(root: root)) } operation: {
            let transfer = FileBrowserTransfer()
            let url = try await transfer.fileForOpening(path: info.path, source: fastSource)
            #expect(try Data(contentsOf: url) == contents)
            #expect(maximum == 4)
        }

        // Low-rate policy (0.5 Mbps / 2.5 Mbps) stays bounded to 2 × 128 KiB chunks.
        let slowSize = slowPolicy.chunkBytes * 4 + 7
        let slowContents = patternData(size: slowSize)
        let slowInfo = FileBrowserEntry(path: "/Host/slow.dmg", name: "slow.dmg", kind: .unsupported, size: slowSize, revision: "2")
        var slowActive = 0
        var slowMaximum = 0
        var slowMaxChunkRequested = 0
        let slowSource = FileBrowserSource(
            id: "slow-bounded",
            paneID: nil,
            downloadChunkBytes: slowPolicy.chunkBytes,
            downloadWindowChunks: slowPolicy.maximumWindowChunks,
            initialDownloadWindowChunks: slowPolicy.initialWindowChunks,
            downloadChunk: { path, offset, revision, maxBytes in
                slowMaxChunkRequested = max(slowMaxChunkRequested, maxBytes)
                slowActive += 1
                slowMaximum = max(slowMaximum, slowActive)
                defer { slowActive -= 1 }
                try await Task.sleep(for: .milliseconds(25))
                let end = min(offset + maxBytes, slowSize)
                return .chunk(.init(path: path, revision: revision, offset: offset, data: slowContents.subdata(in: offset..<end)))
            }
        ) { operation in
            guard case .info = operation else { throw FileBrowserError.message("Unexpected operation") }
            return .info(slowInfo)
        }
        try await withDependencies { $0[FileBrowserDownloadClient.self] = client(FileBrowserDownloads(root: root)) } operation: {
            let transfer = FileBrowserTransfer()
            let url = try await transfer.fileForOpening(path: slowInfo.path, source: slowSource)
            #expect(try Data(contentsOf: url) == slowContents)
            #expect(slowMaximum == 2)
            #expect(slowMaxChunkRequested == FileBrowserLimits.chunkBytes)
        }
    }

    @Test
    func existingFileBrowserSourcePicksUpLiveDownloadPolicyChangesWithoutRecreatingSource() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        var currentTransport = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 2_500_000)
        let size = FileBrowserLimits.largeDownloadChunkBytes * 6 + 13
        let contents = patternData(size: size)
        let info = FileBrowserEntry(path: "/Host/live.dmg", name: "live.dmg", kind: .unsupported, size: size, revision: "r1")

        var active = 0
        var peakConcurrency = 0
        var requestedMaxBytes: Set<Int> = []

        let source = FileBrowserSource(
            id: "dynamic-host",
            paneID: nil,
            downloadChunkBytes: FileBrowserLimits.chunkBytes,
            downloadWindowChunks: 2,
            initialDownloadWindowChunks: 2,
            downloadPolicy: {
                FileBrowserSource.downloadWindowPolicy(
                    transport: currentTransport,
                    hostChunkBytes: FileBrowserLimits.largeDownloadChunkBytes
                )
            },
            downloadChunk: { path, offset, revision, maxBytes in
                requestedMaxBytes.insert(maxBytes)
                active += 1
                peakConcurrency = max(peakConcurrency, active)
                defer { active -= 1 }
                try await Task.sleep(for: .milliseconds(offset == 0 ? 10 : 30))
                let end = min(offset + maxBytes, size)
                return .chunk(.init(path: path, revision: revision, offset: offset, data: contents.subdata(in: offset..<end)))
            }
        ) { operation in
            guard case .info = operation else { throw FileBrowserError.message("Unexpected operation") }
            return .info(info)
        }

        try await withDependencies { $0[FileBrowserDownloadClient.self] = client(FileBrowserDownloads(root: root)) } operation: {
            let transfer = FileBrowserTransfer()

            // 1) Initial 2.5 Mbps uses 2 × 128 KiB.
            let url1 = try await transfer.fileForOpening(path: info.path, source: source)
            #expect(try Data(contentsOf: url1) == contents)
            #expect(peakConcurrency == 2)
            #expect(requestedMaxBytes == [FileBrowserLimits.chunkBytes])

            // 2) Live upgrade to 100 Mbps on the SAME source immediately uses 512 KiB and ramps to 4.
            currentTransport = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 100_000_000)
            peakConcurrency = 0
            requestedMaxBytes.removeAll()
            let url2 = try await transfer.fileForOpening(path: info.path, source: source)
            #expect(try Data(contentsOf: url2) == contents)
            #expect(peakConcurrency == 4)
            #expect(requestedMaxBytes == [FileBrowserLimits.largeDownloadChunkBytes])

            // 3) Live downgrade to 0.5 Mbps on the SAME source returns to 2 × 128 KiB.
            currentTransport = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 500_000)
            peakConcurrency = 0
            requestedMaxBytes.removeAll()
            let url3 = try await transfer.fileForOpening(path: info.path, source: source)
            #expect(try Data(contentsOf: url3) == contents)
            #expect(peakConcurrency == 2)
            #expect(requestedMaxBytes == [FileBrowserLimits.chunkBytes])
        }
    }

    private func patternData(size: Int) -> Data {
        var data = Data()
        data.reserveCapacity(size)
        var block = 0
        while data.count < size {
            let count = min(65_536, size - data.count)
            data.append(Data(repeating: UInt8(block % 251), count: count))
            block += 1
        }
        return data
    }

    @Test
    func midDownloadDowngradeStopsOversizedReplenishmentAndSwitchesToSmallChunks() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        var currentTransport = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 100_000_000)
        let largeChunk = FileBrowserLimits.largeDownloadChunkBytes
        let smallChunk = FileBrowserLimits.chunkBytes
        let size = largeChunk * 7 + 17
        let contents = patternData(size: size)
        let info = FileBrowserEntry(path: "/Host/mid-downgrade.dmg", name: "mid-downgrade.dmg", kind: .unsupported, size: size, revision: "m1")

        var recordedRequests: [(offset: Int, maxBytes: Int)] = []
        var chunkGates: [Int: CheckedContinuation<Void, Never>] = [:]
        var arrivedWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
        var releasedOffsets: Set<Int> = []
        var activeSmallAfterDowngrade = 0
        var peakSmallConcurrencyAfterDowngrade = 0
        let gatedOffsets: Set<Int> = [largeChunk, largeChunk * 2, largeChunk * 3, largeChunk * 4]

        func waitUntilRequested(_ offset: Int) async {
            if recordedRequests.contains(where: { $0.offset == offset }) {
                return
            }
            await withCheckedContinuation { continuation in
                arrivedWaiters[offset] = continuation
            }
        }

        func releaseChunk(_ offset: Int) {
            releasedOffsets.insert(offset)
            chunkGates.removeValue(forKey: offset)?.resume()
        }

        let source = FileBrowserSource(
            id: "mid-downgrade-host",
            paneID: nil,
            downloadChunkBytes: largeChunk,
            downloadWindowChunks: FileBrowserLimits.downloadWindowChunks,
            initialDownloadWindowChunks: 2,
            downloadPolicy: {
                FileBrowserSource.downloadWindowPolicy(
                    transport: currentTransport,
                    hostChunkBytes: largeChunk
                )
            },
            downloadChunk: { path, offset, revision, maxBytes in
                recordedRequests.append((offset, maxBytes))
                arrivedWaiters.removeValue(forKey: offset)?.resume()
                if gatedOffsets.contains(offset), !releasedOffsets.contains(offset) {
                    await withCheckedContinuation { continuation in
                        chunkGates[offset] = continuation
                    }
                } else if maxBytes == smallChunk {
                    activeSmallAfterDowngrade += 1
                    peakSmallConcurrencyAfterDowngrade = max(peakSmallConcurrencyAfterDowngrade, activeSmallAfterDowngrade)
                    defer { activeSmallAfterDowngrade -= 1 }
                    try await Task.sleep(for: .milliseconds(15))
                }
                let end = min(offset + maxBytes, size)
                return .chunk(.init(path: path, revision: revision, offset: offset, data: contents.subdata(in: offset..<end)))
            }
        ) { operation in
            guard case .info = operation else { throw FileBrowserError.message("Unexpected operation") }
            return .info(info)
        }

        try await withDependencies { $0[FileBrowserDownloadClient.self] = client(FileBrowserDownloads(root: root)) } operation: {
            let transfer = FileBrowserTransfer()
            let downloadTask = Task { try await transfer.fileForOpening(path: info.path, source: source) }
            defer {
                for offset in gatedOffsets {
                    releaseChunk(offset)
                }
            }

            // Wait until chunk 0 finishes and the high-rate pipeline fills chunks 1..4 (4 × 512 KiB in flight).
            for index in 1...4 {
                await waitUntilRequested(largeChunk * index)
            }
            #expect(recordedRequests.count == 5)

            // Downgrade live transport to 0.5 Mbps (2 × 128 KiB = 256 KiB budget) before chunk 1 finishes.
            currentTransport = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 500_000)

            // Release chunks 1, 2, 3 one by one: while 3, 2, or even 1 × 512 KiB remains in flight
            // (> 256 KiB budget), no offset >= 5 × 512 KiB may be dispatched.
            for index in 1...3 {
                releaseChunk(largeChunk * index)
                try await Task.sleep(for: .milliseconds(25))
                #expect(recordedRequests.count == 5)
            }

            // Releasing the last 512 KiB chunk drains oversized bytes; the tail resumes with 2 × 128 KiB.
            releaseChunk(largeChunk * 4)
            let url = try await downloadTask.value
            #expect(try Data(contentsOf: url) == contents)
            let postDrainRequests = recordedRequests.filter { $0.offset >= largeChunk * 5 }
            #expect(!postDrainRequests.isEmpty)
            #expect(postDrainRequests.allSatisfy { $0.maxBytes == smallChunk })
            #expect(peakSmallConcurrencyAfterDowngrade == 2)
        }
    }

    @Test
    func midDownloadPreDowngradeTimeoutRetriesAtSmallerChunkSizeWhileCurrentSizeTimeoutFails() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        var currentTransport = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 100_000_000)
        let largeChunk = FileBrowserLimits.largeDownloadChunkBytes
        let smallChunk = FileBrowserLimits.chunkBytes
        let size = largeChunk * 2 + 19
        let contents = patternData(size: size)
        let info = FileBrowserEntry(path: "/Host/retry-downgrade.dmg", name: "retry-downgrade.dmg", kind: .unsupported, size: size, revision: "t1")

        var requestsAtSecondOffset: [Int] = []
        let source = FileBrowserSource(
            id: "retry-downgrade-host",
            paneID: nil,
            downloadChunkBytes: largeChunk,
            downloadWindowChunks: FileBrowserLimits.downloadWindowChunks,
            initialDownloadWindowChunks: 2,
            downloadPolicy: {
                FileBrowserSource.downloadWindowPolicy(
                    transport: currentTransport,
                    hostChunkBytes: largeChunk
                )
            },
            downloadChunk: { path, offset, revision, maxBytes in
                if offset == largeChunk {
                    requestsAtSecondOffset.append(maxBytes)
                    if maxBytes == largeChunk {
                        // Simulate a pre-downgrade 512 KiB chunk timing out after the Relay dropped to 0.5 Mbps.
                        currentTransport = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 500_000)
                        try await Task.sleep(for: .milliseconds(15))
                        throw ViewerRelayClientError.timeout
                    }
                }
                let end = min(offset + maxBytes, size)
                return .chunk(.init(path: path, revision: revision, offset: offset, data: contents.subdata(in: offset..<end)))
            }
        ) { operation in
            guard case .info = operation else { throw FileBrowserError.message("Unexpected operation") }
            return .info(info)
        }

        try await withDependencies { $0[FileBrowserDownloadClient.self] = client(FileBrowserDownloads(root: root)) } operation: {
            let transfer = FileBrowserTransfer()
            let url = try await transfer.fileForOpening(path: info.path, source: source)
            #expect(try Data(contentsOf: url) == contents)
            #expect(requestsAtSecondOffset == [largeChunk, smallChunk])

            // When already on the downgraded chunk size, a timeout must fail instead of looping.
            var smallTimeouts = 0
            let failingSource = FileBrowserSource(
                id: "failing-small-host",
                paneID: nil,
                downloadChunkBytes: smallChunk,
                downloadWindowChunks: 2,
                initialDownloadWindowChunks: 2,
                downloadPolicy: {
                    FileBrowserSource.downloadWindowPolicy(
                        transport: RelayTransportConfig.recommended(rateLimitBitsPerSecond: 500_000),
                        hostChunkBytes: largeChunk
                    )
                },
                downloadChunk: { _, _, _, _ in
                    smallTimeouts += 1
                    throw ViewerRelayClientError.timeout
                }
            ) { operation in
                guard case .info = operation else { throw FileBrowserError.message("Unexpected operation") }
                return .info(info)
            }
            await #expect {
                _ = try await transfer.fileForOpening(path: info.path, source: failingSource)
            } throws: { error in
                if case ViewerRelayClientError.timeout = error {
                    return true
                }
                return false
            }
            #expect(smallTimeouts <= 2)
        }
    }

    @Test
    func midDownloadUpgradePreservesMixedChunkSizesWithoutFalseShortReads() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        var currentTransport = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 2_500_000)
        let largeChunk = FileBrowserLimits.largeDownloadChunkBytes
        let smallChunk = FileBrowserLimits.chunkBytes
        let size = smallChunk * 2 + largeChunk * 3 + 29
        let contents = patternData(size: size)
        let info = FileBrowserEntry(path: "/Host/mid-upgrade.dmg", name: "mid-upgrade.dmg", kind: .unsupported, size: size, revision: "u1")

        var recordedRequests: [(offset: Int, maxBytes: Int)] = []
        let source = FileBrowserSource(
            id: "mid-upgrade-host",
            paneID: nil,
            downloadChunkBytes: smallChunk,
            downloadWindowChunks: 2,
            initialDownloadWindowChunks: 2,
            downloadPolicy: {
                FileBrowserSource.downloadWindowPolicy(
                    transport: currentTransport,
                    hostChunkBytes: largeChunk
                )
            },
            downloadChunk: { path, offset, revision, maxBytes in
                recordedRequests.append((offset, maxBytes))
                if offset == 0 {
                    currentTransport = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 100_000_000)
                }
                try await Task.sleep(for: .milliseconds(offset == 0 ? 5 : 15))
                let end = min(offset + maxBytes, size)
                return .chunk(.init(path: path, revision: revision, offset: offset, data: contents.subdata(in: offset..<end)))
            }
        ) { operation in
            guard case .info = operation else { throw FileBrowserError.message("Unexpected operation") }
            return .info(info)
        }

        try await withDependencies { $0[FileBrowserDownloadClient.self] = client(FileBrowserDownloads(root: root)) } operation: {
            let transfer = FileBrowserTransfer()
            let url = try await transfer.fileForOpening(path: info.path, source: source)
            #expect(try Data(contentsOf: url) == contents)
            #expect(recordedRequests.contains { $0.offset == 0 && $0.maxBytes == smallChunk })
            #expect(recordedRequests.contains { $0.offset == smallChunk && $0.maxBytes == smallChunk })
            #expect(recordedRequests.contains { $0.offset == smallChunk * 2 && $0.maxBytes == largeChunk })
            // No duplicate request for offset `smallChunk` (i.e. chunk 1 was not falsely treated as a short read).
            #expect(recordedRequests.count(where: { $0.offset == smallChunk }) == 1)
        }
    }
}
