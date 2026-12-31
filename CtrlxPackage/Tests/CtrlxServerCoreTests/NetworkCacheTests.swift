@testable import CtrlxCore
import Foundation
import Testing
@testable import CtrlxServerCore

struct NetworkCacheTests {
    @Test("Network cleanup clears an isolated URL cache and reports its configured capacity")
    func cleanup() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-network-cache-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = URLCache(memoryCapacity: 1_024 * 1_024, diskCapacity: 0, directory: directory)
        let request = try URLRequest(url: #require(URL(string: "https://cache-test.invalid/resource")))
        let response = try URLResponse(url: #require(request.url), mimeType: "text/plain", expectedContentLength: 8, textEncodingName: "utf-8")
        cache.storeCachedResponse(CachedURLResponse(response: response, data: Data(repeating: 1, count: 8), storagePolicy: .allowedInMemoryOnly), for: request)
        #expect(cache.cachedResponse(for: request) != nil)
        let client = NetworkCacheClient.live(cache: cache)
        let info = await client.info()
        #expect(info.memoryCapacity == 1_024 * 1_024 && info.diskCapacity == 0)
        #expect(info.memoryBytes > 0)
        let remaining = await client.clear()
        #expect(cache.cachedResponse(for: request) == nil)
        #expect(remaining.memoryBytes == 0 && remaining.diskBytes == 0)
    }
}
