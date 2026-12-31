import ConcurrencyExtras
import CtrlxCore
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

struct HostUtilityCLIServiceTests {
    @Test(.timeLimit(.minutes(1)))
    func overlappingSpeedTestsDoNotStartAnotherQuotaConsumingTransfer() async {
        let started = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        await withDependencies {
            $0[RelaySpeedTestClient.self].run = { _, _, _ in
                started.continuation.yield(())
                for await _ in release.stream {
                    break
                }
                return .init(connectionMilliseconds: 1, latencyMilliseconds: [1], uploadMbps: 1, downloadMbps: 1)
            }
        } operation: {
            let api = HostUtilityCLIService(), request = JSONRPCRequest(id: "test", method: "relay.speedTest", params: [:])
            let first = Task { await api.handle(request, server: "wss://fixture", hostIDs: []) }
            var iterator = started.stream.makeAsyncIterator()
            _ = await iterator.next()
            #expect(await !api.handle(request, server: "wss://fixture", hostIDs: []).ok)
            release.continuation.yield(())
            #expect(await first.value.ok)
            started.continuation.finish()
            release.continuation.finish()
        }
    }

    @Test
    func cacheCleanupUsesTheSameScopedClientsAsSettings() async {
        let cleaned = LockIsolated([String]())
        let info = FileBrowserDownloadCacheInfo(directory: URL(fileURLWithPath: "/cache/files"), exists: true, sizeBytes: 100, reclaimableBytes: 40, maximumBytes: 1_000)
        let network = NetworkCacheInfo(diskBytes: 50, memoryBytes: 25, diskCapacity: 500, memoryCapacity: 250)
        await withDependencies {
            $0[FileBrowserDownloadClient.self].cacheInfo = { info }
            $0[FileBrowserDownloadClient.self].cleanCache = { cleaned.withValue { $0.append("files") }
                return info
            }
            $0[NetworkCacheClient.self] = .init(info: { network }, clear: { cleaned.withValue { $0.append("network") }
                return network
            })
        } operation: {
            let api = HostUtilityCLIService()
            let read = await api.handle(.init(id: "test", method: "cache.info", params: [:]), server: "", hostIDs: [])
            #expect(read.ok && cleaned.value.isEmpty)
            #expect(await api.handle(.init(id: "test", method: "cache.clean", params: ["kind": .string("files")]), server: "", hostIDs: []).ok)
            #expect(cleaned.value == ["files"])
            #expect(await api.handle(.init(id: "test", method: "cache.clean", params: ["kind": .string("network")]), server: "", hostIDs: []).ok)
            #expect(cleaned.value == ["files", "network"])
            #expect(await !api.handle(.init(id: "test", method: "cache.clean", params: ["kind": .string("everything")]), server: "", hostIDs: []).ok)
            #expect(cleaned.value == ["files", "network"])
        }
    }

    @Test
    func networkCleanupDoesNotDependOnReadableFileCache() async {
        let cleared = LockIsolated(false)
        await withDependencies {
            $0[NetworkCacheClient.self] = .init(info: { .init(diskBytes: 0, memoryBytes: 0, diskCapacity: 100, memoryCapacity: 100) }, clear: { cleared.setValue(true)
                return .init(diskBytes: 0, memoryBytes: 0, diskCapacity: 100, memoryCapacity: 100)
            })
        } operation: {
            let response = await HostUtilityCLIService().handle(.init(id: "test", method: "cache.clean", params: ["kind": .string("network")]), server: "", hostIDs: [])
            #expect(response.ok && cleared.value && response.result?["files"] == nil)
        }
    }

    @Test
    func speedTestKeepsServerCredentialScopeAndReturnsMeasuredMetrics() async {
        let calls = LockIsolated([(String, [String])]())
        await withDependencies {
            $0[RelaySpeedTestClient.self].run = { server, hosts, progress in
                calls.withValue { $0.append((server, hosts)) }
                await progress(.init(phase: .latency))
                return .init(connectionMilliseconds: 10, latencyMilliseconds: [20, 24, 22], uploadMbps: 80, downloadMbps: 120)
            }
        } operation: {
            let api = HostUtilityCLIService()
            let result = await api.handle(.init(id: "test", method: "relay.speedTest", params: [:]), server: "wss://configured.test", hostIDs: ["paired"])
            #expect(result.ok && result.result?["latency_ms"] == .double(22) && result.result?["upload_mbps"] == .double(80))
            #expect(calls.value.first?.0 == "wss://configured.test" && calls.value.first?.1 == ["paired"])
            #expect(await api.handle(.init(id: "test", method: "relay.speedTest", params: ["server": .string("wss://other.test")]), server: "unused", hostIDs: []).ok)
            #expect(calls.value.last?.0 == "wss://other.test")
        }
    }
}
