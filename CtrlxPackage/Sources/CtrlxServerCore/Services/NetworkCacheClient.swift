import Dependencies
import DependenciesMacros
import Foundation

package struct NetworkCacheInfo: Equatable, Sendable {
    package let diskBytes: Int64
    package let memoryBytes: Int64
    package let diskCapacity: Int64
    package let memoryCapacity: Int64
}

@DependencyClient
package struct NetworkCacheClient: Sendable {
    package var info: @Sendable () async -> NetworkCacheInfo = { .init(diskBytes: 0, memoryBytes: 0, diskCapacity: 0, memoryCapacity: 0) }
    package var clear: @Sendable () async -> NetworkCacheInfo = { .init(diskBytes: 0, memoryBytes: 0, diskCapacity: 0, memoryCapacity: 0) }
}

extension NetworkCacheClient: DependencyKey {
    package static let liveValue = live(cache: .shared)

    package static func live(cache: URLCache) -> Self {
        let storage = NetworkCacheStorage(cache: cache)
        return Self(info: { await storage.info() }, clear: { await storage.clear() })
    }
}

private actor NetworkCacheStorage {
    package let cache: URLCache

    package init(cache: URLCache) {
        self.cache = cache
    }

    package func info() -> NetworkCacheInfo {
        NetworkCacheInfo(
            diskBytes: Int64(cache.currentDiskUsage), memoryBytes: Int64(cache.currentMemoryUsage),
            diskCapacity: Int64(cache.diskCapacity), memoryCapacity: Int64(cache.memoryCapacity)
        )
    }

    package func clear() -> NetworkCacheInfo {
        cache.removeAllCachedResponses()
        return info()
    }
}
