import Dependencies
import DependenciesMacros
import Foundation

struct NetworkCacheInfo: Equatable, Sendable {
    let diskBytes: Int64
    let memoryBytes: Int64
    let diskCapacity: Int64
    let memoryCapacity: Int64
}

@DependencyClient
struct NetworkCacheClient: Sendable {
    var info: @Sendable () async -> NetworkCacheInfo = { .init(diskBytes: 0, memoryBytes: 0, diskCapacity: 0, memoryCapacity: 0) }
    var clear: @Sendable () async -> NetworkCacheInfo = { .init(diskBytes: 0, memoryBytes: 0, diskCapacity: 0, memoryCapacity: 0) }
}

extension NetworkCacheClient: DependencyKey {
    static let liveValue = live(cache: .shared)

    static func live(cache: URLCache) -> Self {
        let storage = NetworkCacheStorage(cache: cache)
        return Self(info: { await storage.info() }, clear: { await storage.clear() })
    }
}

private actor NetworkCacheStorage {
    let cache: URLCache

    init(cache: URLCache) {
        self.cache = cache
    }

    func info() -> NetworkCacheInfo {
        NetworkCacheInfo(
            diskBytes: Int64(cache.currentDiskUsage), memoryBytes: Int64(cache.currentMemoryUsage),
            diskCapacity: Int64(cache.diskCapacity), memoryCapacity: Int64(cache.memoryCapacity)
        )
    }

    func clear() -> NetworkCacheInfo {
        cache.removeAllCachedResponses()
        return info()
    }
}
